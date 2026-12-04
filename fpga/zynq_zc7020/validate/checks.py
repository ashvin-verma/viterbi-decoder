"""Checks of the decoder, the transmitter and the switching between them,
written against fbdev.FrameBuf so that they run unchanged on the RTL simulation
(sim/test_txrx.py) and on the board (run_validation.py).

Every check returns a one-line summary and raises AssertionError on a failure.
Sizes come from the caller: a few frames in simulation, thousands on hardware.
"""
import random
import time

import numpy as np

import ccsds_ref as cc
import fbdev as fd
import vitref as vr

CCSDS_G0, CCSDS_G1 = 0o117, 0o155      # 171/133 as masks on {state, new_bit}
REVERSED_G0, REVERSED_G1 = 0o171, 0o133


class Ctx:
    def __init__(self, fb, seed=1, log=print):
        self.fb = fb
        self.log = log
        self.seed = seed
        self.info = fb.identify()
        i = self.info
        assert i["valid"], f"HW_CONFIG 0x{i['hw_config']:08x}: no frame buffer here"
        self.code = vr.Code(i["k"], i["g0"], i["g1"], i["d"])
        self.k, self.d, self.m = i["k"], i["d"], i["k"] - 1
        self.ccsds_order = (i["k"] == 7 and i["g0"] == CCSDS_G0 and i["g1"] == CCSDS_G1)
        self.reversed_order = (i["k"] == 7 and i["g0"] == REVERSED_G0 and i["g1"] == REVERSED_G1)
        self.sym_period = max(self.code.s, self.code.rows) + 4     # clocks per symbol

    def rng(self, salt):
        return random.Random(f"{self.seed}/{salt}")


def describe(info):
    s = (f"K={info['k']} D={info['d']} G0={info['g0']:o} G1={info['g1']:o} (octal masks, new bit in LSB)")
    if info.get("has_tx"):
        s += (f", metric bits {info['wm']}, taps {'yes' if info['dbg'] else 'no'}, "
              f"BER lanes {info['lanes']} x Wm {info['ber_wm']}"
              f"{' shared bank' if info['ber_txpar'] else ''}, variant {info['variant']}, "
              f"src tree {info['src_id']:08x}")
    else:
        s += ", no transmit engine (older bitstream)"
    return s


# =============================================================================
# helpers
# =============================================================================
def bsc(symbols, p, rng):
    """Flip each of the two coded bits of every symbol with probability p."""
    if p <= 0:
        return list(symbols)
    out = []
    for s in symbols:
        if rng.random() < p:
            s ^= 2
        if rng.random() < p:
            s ^= 1
        out.append(s)
    return out


def make_frame(ctx, nbytes, p, rng):
    """A Mode 1 frame of nbytes: random information bits, K-1 tail zeros and
    D-1 zero flush symbols, through a binary symmetric channel."""
    total = 4 * nbytes
    n_info = total - (ctx.d - 1) - ctx.m
    assert n_info >= 1, "frame too short"
    info = [rng.randrange(2) for _ in range(n_info)]
    syms = ctx.code.encode(info) + [0] * (ctx.d - 1)
    assert len(syms) == total
    return info, bsc(syms, p, rng)


def model_outputs(ctx, sym_lists, force0=False):
    """Bytes Mode 1 hands out for each symbol list (streams from reset)."""
    t_max = max(len(s) for s in sym_lists)
    arr = np.zeros((len(sym_lists), t_max), dtype=np.uint8)
    for i, s in enumerate(sym_lists):
        arr[i, :len(s)] = s
    dec = ctx.code.decode_batch(arr, force0)
    return [vr.pack_bits([int(x) for x in dec[i, :len(s) - (ctx.d - 1)]])
            for i, s in enumerate(sym_lists)]


def first_diff(a, b):
    for i, (x, y) in enumerate(zip(a, b)):
        if x != y:
            return i
    return min(len(a), len(b)) if len(a) != len(b) else None


def expect_equal(got, want, what):
    if got != want:
        i = first_diff(got, want)
        raise AssertionError(f"{what}: {len(got)} vs {len(want)} long, first difference at {i}: "
                             f"got {list(got[i:i + 6])} want {list(want[i:i + 6])}")


# =============================================================================
# identity / register map
# =============================================================================
def check_identity(ctx, expect=None):
    """expect: {"k","d","g0","g1"} from the chip's project.v, optionally
    "src_id", "variant", "wm", "dbg"."""
    i = ctx.info
    assert i["has_tx"], "bitstream has no transmit engine"
    for key, val in (expect or {}).items():
        if val is None:
            continue
        got = i.get(key)
        fmt = (lambda v: f"0x{v:08x}") if key == "src_id" else (
            (lambda v: f"0o{v:o}") if key in ("g0", "g1") else str)
        assert got == val, f"{key}: bitstream has {fmt(got)}, expected {fmt(val)}"
    assert i["ber_k"] == i["k"], "BER tester reports another K"
    if i["lanes"]:
        assert i["ber_lanes_status"] == i["lanes"], "BER lane count: STATUS and FEATURES differ"
    return describe(i)


def check_register_map(ctx):
    """Holes still read 0xDEADBEEF and the new read/write registers hold what
    is written, so a host written for the old map sees nothing different."""
    fb = ctx.fb
    fb.soft_reset()
    p = fd.Plan()
    holes = [0x04C, 0x0FC, 0x180, 0x600, 0x900, 0x1800, 0x2000]
    hh = [p.r(a) for a in holes]
    p.w(fd.TX_CFG, 0xA5C301BE)
    p.w(fd.TX_LEN, 0x123)
    p.w(fd.TX_DELAY, 0xABCDEF)
    p.w(fd.TX_STOP, 0x123456)
    p.w(fd.RX_CFG, 3)
    p.w(fd.FRAME_LEN, 77)
    hr = p.r(fd.TX_CFG, 2)
    hd = p.r(fd.TX_DELAY, 2)
    hx = p.r(fd.RX_CFG)
    hf = p.r(fd.FRAME_LEN)
    hs = p.r(fd.STATUS)
    ht = p.r(fd.TX_STATUS)
    p.w(fd.TX_CFG, 0)
    p.w(fd.TX_LEN, 0)
    p.w(fd.TX_DELAY, 0)
    p.w(fd.TX_STOP, 0)
    p.w(fd.RX_CFG, 0)
    p.run(fb.bus)
    for a, h in zip(holes, hh):
        assert p[h][0] == fd.UNMAPPED, f"0x{a:03x} reads 0x{p[h][0]:08x}, not 0xDEADBEEF"
    assert p[hr] == [0xA5C301BE, 0x123], [hex(v) for v in p[hr]]
    assert p[hd] == [0xABCDEF, 0x123456], [hex(v) for v in p[hd]]
    assert p[hx][0] == 3 and p[hf][0] == 77
    assert p[hs][0] & 0xFF == 0, f"STATUS after soft reset: 0x{p[hs][0]:x}"
    assert p[ht][0] & 0x7F == 0, f"TX_STATUS after soft reset: 0x{p[ht][0]:x}"
    return f"{len(holes)} holes read 0xDEADBEEF, new registers read back"


# =============================================================================
# decoder, Mode 1 frames
# =============================================================================
def check_frames(ctx, n_frames, flip_rates=(0.0, 0.02, 0.05, 0.09), force0=False, batch=40,
                 min_bytes=None, max_bytes=256, salt="frames"):
    """Frames with a rst_n pulse each (the path the web demo uses). Every
    output byte must equal the software model's; without noise also the
    information bits."""
    fb, rng = ctx.fb, ctx.rng(f"{salt}/{force0}")
    lo = min_bytes or (ctx.d + ctx.m + 3) // 4 + 2
    p0 = fd.Plan()
    p0.w(fd.RX_CFG, 1 if force0 else 0)
    p0.run(fb.bus)
    n_bits = n_err = n_clean = 0
    done = 0
    while done < n_frames:
        todo = min(batch, n_frames - done)
        frames = []
        for i in range(todo):
            rate = flip_rates[(done + i) % len(flip_rates)]
            nbytes = max_bytes if (done + i) % 7 == 0 else rng.randint(lo, max_bytes)
            info, syms = make_frame(ctx, nbytes, rate, rng)
            frames.append((info, syms, rate))
        want = model_outputs(ctx, [f[1] for f in frames], force0)
        p = fd.Plan()
        hs = [fb.plan_decode(p, vr.pack_symbols(f[1])) for f in frames]
        p.run(fb.bus)
        for j, (h, (info, syms, rate), w) in enumerate(zip(hs, frames, want)):
            got = fb.decode_result(p, h)
            expect_equal(got, w, f"frame {done + j} ({len(syms) // 4} bytes, flip rate {rate})")
            bits = vr.unpack_bits(got)
            n = min(len(bits), len(info))
            e = sum(a != b for a, b in zip(bits, info))
            if rate == 0:
                assert e == 0 and n >= len(info) - 7, f"frame {done + j}: clean frame decoded wrong"
                n_clean += 1
            n_bits += n
            n_err += e
        done += todo
    p0 = fd.Plan()
    p0.w(fd.RX_CFG, 0)
    p0.run(fb.bus)
    return (f"{n_frames} frames{' with force_state0' if force0 else ''}, every output byte equals "
            f"the model ({n_clean} without noise; {n_err}/{n_bits} residual bit errors on the noisy ones)")


def check_stream(ctx, n_chunks, p=0.0, salt="stream", chunk_batch=16):
    """One stream of n_chunks x 1024 symbols, fed 256 bytes at a time with no
    reset in between (CTRL[2]): the decoder, the unpacker and the packer carry
    their state from one buffer to the next."""
    fb, rng = ctx.fb, ctx.rng(f"{salt}/{p}")
    total = 1024 * n_chunks
    n_info = total - (ctx.d - 1) - ctx.m
    info = [rng.randrange(2) for _ in range(n_info)]
    syms = bsc(ctx.code.encode(info) + [0] * (ctx.d - 1), p, rng)
    want = model_outputs(ctx, [syms])[0]
    data = vr.pack_symbols(syms)
    got = bytearray()
    for i in range(0, n_chunks, chunk_batch):
        part = data[256 * i:256 * (i + chunk_batch)]
        got += fb.decode_stream(part, first_no_rst=(i > 0))
    expect_equal(bytes(got), want, f"stream of {total} symbols, flip rate {p}")
    bits = vr.unpack_bits(got)
    e = sum(a != b for a, b in zip(bits, info))
    if p == 0:
        assert e == 0, "clean stream decoded wrong"
    return f"{total} symbols in {n_chunks} buffers without reset, flip rate {p}: equals the model ({e} residual errors)"


# =============================================================================
# transmitter
# =============================================================================
def _tx_case(ctx, data, rate=0, rs=0, rand=1, bypass=0, first=1, pattern=0xFF, gap=0, what=""):
    cfg = fd.tx_cfg(rate=rate, rs=rs, rand=rand, bypass=bypass, first=first, pattern=pattern, gap=gap)
    want = cc.tx_reference(data, rand, bypass, rs, rate, bool(first))
    r = ctx.fb.tx(data, cfg, n_cap=len(want) + 8)
    tag = (f"TX {what or ''} rate {cc.RATE_NAME[rate]} rs={rs} rand={rand} bypass={bypass} "
           f"first={first} ready=0x{pattern:02x} gap={gap} len={len(data)}")
    assert not r["wdog"] and not r["ovf"] and not r["stopped"], f"{tag}: status 0x{r['status']:x}"
    assert not r["tx_on"], f"{tag}: ui_in[6] still high"
    assert r["nbytes"] == len(data), f"{tag}: chip took {r['nbytes']} bytes"
    assert r["nsym"] == len(want), f"{tag}: {r['nsym']} symbols, expected {len(want)}"
    expect_equal(r["cap"], want, tag)
    return len(want)


def check_tx_configs(ctx, n_random=6, salt="txcfg"):
    """Every rate, with and without Reed-Solomon, randomizer and encoder
    bypass, slow symbol readers and gaps between bytes: every captured symbol,
    single-symbol flag and ASM marker equals the software CCSDS reference."""
    rng = ctx.rng(salt)
    n_sym = n_runs = 0
    rnd = lambda n: bytes(rng.randrange(256) for _ in range(n))
    fixed = [dict(data=rnd(40), rate=0, rand=1), dict(data=rnd(31), rate=0, rand=0),
             dict(data=rnd(256), rate=0, rand=1, bypass=1),
             dict(data=rnd(223), rate=0, rs=1, rand=1),
             dict(data=rnd(256), rate=0, rs=1, rand=1, pattern=0x29, gap=3),
             dict(data=rnd(50), rate=0, rand=1, first=0),
             dict(data=rnd(1), rate=0, rand=1)]
    fixed += [dict(data=rnd(223), rate=r, rs=1, rand=1, pattern=(0xFF if r % 2 else 0xB5)) for r in (1, 2, 3, 4)]
    fixed += [dict(data=rnd(37), rate=r, rand=1, gap=r) for r in (1, 2, 3, 4)]
    for c in fixed:
        n_sym += _tx_case(ctx, **c)
        n_runs += 1
    for _ in range(n_random):
        rs = rng.random() < 0.4
        n = rng.choice((223, 224, 256)) if rs else rng.randint(1, 256)
        n_sym += _tx_case(ctx, rnd(n), rate=rng.randrange(5), rs=int(rs), rand=rng.randrange(2),
                          bypass=int(rng.random() < 0.15), first=int(rng.random() < 0.85),
                          pattern=rng.choice((0xFF, 0xFF, 0x55, 0x01, 0xEE, rng.randrange(1, 256))),
                          gap=rng.choice((0, 0, 1, 7, 40)))
        n_runs += 1
    return f"{n_runs} runs, {n_sym} symbols, all equal the reference (rates 1/2 .. 7/8, RS, randomizer, bypass, back-pressure)"


def check_tx_rs_vectors(ctx):
    """The six gr-satellites RS(255,223) codewords of the chip's test suite:
    encoder bypassed, the derandomized bytes must be ASM + data + parity."""
    import json
    with open(cc.rs_vector_file()) as fh:
        words = [bytes.fromhex(c) for c in json.load(fh)["codewords"]]
    for i, cw in enumerate(words):
        data = cw[:cc.RS_K]
        r = ctx.fb.tx(data, fd.tx_cfg(rs=1, rand=1, bypass=1, first=1), n_cap=8 * 259 + 8)
        assert r["nsym"] == 8 * 259, f"vector {i}: {r['nsym']} symbols"
        assert r["cap"][0] & 8 and not any(e & 8 for e in r["cap"][1:]), f"vector {i}: ASM marker"
        got = cc.bytes_msb([e >> 1 & 1 for e in r["cap"]])
        body = bytes(a ^ b for a, b in zip(got[4:], cc.randomizer(255)))
        assert got[:4] == cc.ASM, f"vector {i}: ASM {got[:4].hex()}"
        assert body[:cc.RS_K] == data, f"vector {i}: data"
        assert body[cc.RS_K:] == cw[cc.RS_K:], f"vector {i}: parity differs from gr-satellites"
    return f"{len(words)} gr-satellites codewords: ASM, data and all 32 parity bytes match"


def check_tx_session(ctx, salt="txsess"):
    """Several runs with the transmitter kept on in between (TX_CFG[7]): the
    encoder, the puncture pattern, the randomizer and the RS block run on, and
    a new first-byte flag starts a new ASM."""
    fb, rng = ctx.fb, ctx.rng(salt)
    rnd = lambda n: bytes(rng.randrange(256) for _ in range(n))
    n_sym = 0
    for rate, rs in ((0, 0), (2, 0), (0, 1), (4, 1)):
        model = cc.TxModel(1, 0, rs, rate)
        if rs:
            runs = [(rnd(100), 1), (rnd(123), 0), (rnd(223), 1), (rnd(30), 0)]
        else:
            runs = [(rnd(60), 1), (rnd(45), 0), (rnd(80), 1), (rnd(1), 0)]
        for j, (data, first) in enumerate(runs):
            last = j == len(runs) - 1
            want = model.send(data, bool(first))
            r = fb.tx(data, fd.tx_cfg(rate=rate, rs=rs, rand=1, first=first, stay=not last),
                      n_cap=len(want) + 8)
            tag = f"session rate {cc.RATE_NAME[rate]} rs={rs} run {j}"
            assert r["tx_on"] == (not last), f"{tag}: ui_in[6] is {'high' if r['tx_on'] else 'low'}"
            assert r["nsym"] == len(want), f"{tag}: {r['nsym']} symbols, expected {len(want)}"
            expect_equal(r["cap"], want, tag)
            n_sym += len(want)
    return f"4 sessions of 4 runs, {n_sym} symbols, state carried across runs as in the reference"


# =============================================================================
# transmitter -> decoder
# =============================================================================
TAIL_BYTES = 8     # sent after a frame: the decoder needs symbols behind the last frame bit


def _loopback_tx(ctx, data, rs=1, rand=1):
    """One frame at rate 1/2 (ASM, data, RS parity if on), followed by
    TAIL_BYTES more bytes. Returns (capture entries, stream bytes that went
    into the encoder, frame length in bytes)."""
    model = cc.TxModel(rand, 0, rs, 0)
    want = model.send(data + bytes(TAIL_BYTES), True)
    r = ctx.fb.tx(data + bytes(TAIL_BYTES), fd.tx_cfg(rate=0, rs=rs, rand=rand, first=1), n_cap=len(want) + 8)
    assert r["nsym"] == len(want), f"loopback TX: {r['nsym']} symbols, expected {len(want)}"
    expect_equal(r["cap"], want, "loopback TX symbols")
    n_frame = 4 + len(data) + (32 if rs and len(data) >= cc.RS_K else 0)
    return r["cap"], bytes(model.sent), n_frame


def _check_frame_bytes(got_bits, data, rs, rand, what):
    """got_bits: the transmitter's serial stream as recovered by the decoder.
    It must be the ASM, then the data and (with RS) the parity the software
    encoder computes, randomized if the randomizer is on."""
    n = 4 + len(data) + (32 if rs else 0)
    got = cc.bytes_msb(got_bits[:8 * n])
    assert len(got) == n, f"{what}: only {len(got)} bytes decoded"
    assert got[:4] == cc.ASM, f"{what}: ASM decoded as {got[:4].hex()}"
    body = got[4:]
    if rand:
        body = bytes(x ^ y for x, y in zip(body, cc.randomizer(len(body))))
    bad = sum(x != y for x, y in zip(body[:len(data)], data))
    assert bad == 0, f"{what}: {bad} of {len(data)} data bytes wrong"
    if rs:
        assert body[len(data):] == cc.rs_parity(data), f"{what}: RS parity differs from the software encoder"


LOOP_MODES = (("plain", 0, 0), ("randomizer", 0, 1), ("RS", 1, 0), ("RS + randomizer", 1, 1))


def check_loopback(ctx, n_frames=2, salt="loop", noise=(0.0, 0.01), modes=LOOP_MODES):
    """The transmitter's own symbols through the decoder, forward in time as
    the datasheet describes: capture a frame, undo the G2 inversion, pack 4
    symbols to a byte and decode in Mode 1 with no rst_n (the receive path was
    reset by transmit mode only). The decoded bytes must be the ASM, the data
    and, with Reed-Solomon on, the 32 parity bytes of the software encoder.
    Each frame is also decoded with channel errors added, and every decoder
    output byte compared with the software model."""
    fb, rng = ctx.fb, ctx.rng(salt)
    assert ctx.k == 7, "the transmitter's code is K=7"
    n_ok = 0
    counts = {}
    for f in range(n_frames):
        for name, rs, rand in modes:
            n_data = cc.RS_K if rs else rng.choice((1, 16, 100, 223, 244))
            data = bytes(rng.randrange(256) for _ in range(n_data))
            cap, sent, n_frame = _loopback_tx(ctx, data, rs, rand)
            syms = cc.loopback_symbols(cap)
            want_bits = cc.bits_msb(sent)[:8 * n_frame]
            for p in noise:
                noisy = bsc(syms, p, rng) + [0] * (ctx.d - 1)
                want = model_outputs(ctx, [noisy])[0]
                # a 1-clock transmit pulse first: every decode here starts from
                # the reset transmit mode gives, never from rst_n
                fb.tx(b"", fd.tx_cfg(first=0), stop=1, n_cap=0)
                got = fb.decode_stream(vr.pack_symbols(noisy), first_no_rst=True)
                bits = vr.unpack_bits(got)
                e = sum(x != y for x, y in zip(bits[:8 * n_frame], want_bits))
                tag = f"loopback frame {f} ({name}, {n_data} data bytes, flip rate {p})"
                if not ctx.ccsds_order:
                    raise AssertionError(
                        f"forward loopback: {e} of {8 * n_frame} bits wrong. The decoder's generators "
                        f"(masks {ctx.info['g0']:o}/{ctx.info['g1']:o} octal) are not the transmitter's "
                        f"(117/155): it cannot decode the transmitter in forward time")
                expect_equal(got, want, f"{tag}: decoder output vs model")
                if p == 0:
                    assert e == 0, f"{tag}: {e} bits differ from what the transmitter sent"
                    _check_frame_bytes(bits, data, rs, rand, tag)
                else:
                    assert e <= 24, f"{tag}: {e} bit errors left"
                n_ok += 1
            counts[name] = counts.get(name, 0) + 1
    kinds = ", ".join(f"{v} {k}" for k, v in counts.items())
    return (f"{sum(counts.values())} frames ({kinds}): transmitter symbols decoded forward, ASM + data"
            f" + RS parity recovered and equal to the software encoders ({n_ok} decodes incl. noisy copies)")


def check_loopback_reversed(ctx, n_frames=1, salt="looprev"):
    """Diagnostic for a decoder with bit-reversed generators (171/133 read with
    the new bit in the LSB, as bitstreams before the chip fix have): it decodes
    the transmitter only when the captured stream is played backwards."""
    fb, rng = ctx.fb, ctx.rng(salt)
    for f in range(n_frames):
        data = bytes(rng.randrange(256) for _ in range(cc.RS_K))
        cap, sent, n_frame = _loopback_tx(ctx, data, 1, 1)
        syms = cc.loopback_symbols(cap)
        t = len(syms)
        fb.tx(b"", fd.tx_cfg(first=0), stop=1, n_cap=0)
        got = fb.decode_stream(vr.pack_symbols(syms[::-1] + [0] * (ctx.d - 1)), first_no_rst=True)
        dec = vr.unpack_bits(got)
        # decoded bit m is transmitted bit t-7-m
        bits = [dec[t - 7 - k] for k in range(8 * n_frame)]
        _check_frame_bytes(bits, data, 1, 1, f"reversed loopback frame {f}")
    return f"{n_frames} RS frames recovered from the time-reversed symbol stream (diagnostic)"


# =============================================================================
# switching between decode and transmit
# =============================================================================
M1_AFTER_TX = [(0, 0, 1), (0, 0, 1), (1, 1, 0)]   # byte_in_ready, rx_sym_ready, busy


def _post_m1(post):
    return [(v & 1, v >> 2 & 1, v >> 3 & 1) for v in post]


def check_ready_hold(ctx):
    """uo_out at the clock edges after ui_in[6] falls: the receive path shows
    'not ready' for two edges and is back on the third, in Mode 0 and Mode 1,
    after a 1-clock pulse and after a whole frame."""
    fb, rng = ctx.fb, ctx.rng("hold")
    seen = []
    # Mode 0: after a soft reset the frame controller holds ui_in[7] low
    for stop, data in ((1, b""), (3, b""), (0, bytes(rng.randrange(256) for _ in range(20)))):
        fb.soft_reset()
        r = fb.tx(data, fd.tx_cfg(rand=1, first=1), stop=stop, n_cap=0)
        ready = [v >> 2 & 1 for v in r["post"]]
        assert ready == [0, 0, 1, 1], f"Mode 0, ui_in[6] high {stop or 'a frame'}: rx_sym_ready {ready}"
        assert all(v & 0x3 == 0 for v in r["post"]), f"Mode 0: decoded-bit pins {r['post']}"
        seen.append(ready)
    # Mode 1: a decode leaves ui_in[7] high
    frame = vr.pack_symbols(make_frame(ctx, 16, 0.0, rng)[1])
    for stop, data in ((1, b""), (2, b""), (0, bytes(rng.randrange(256) for _ in range(20)))):
        fb.decode(frame)
        r = fb.tx(data, fd.tx_cfg(rand=1, first=1), stop=stop, n_cap=0)
        got = _post_m1(r["post"])
        assert got[:3] == M1_AFTER_TX and got[3] == (1, 1, 0), \
            f"Mode 1, ui_in[6] high {stop or 'a frame'}: byte_in_ready/rx_sym_ready/busy {got}"
    return "Mode 0 and Mode 1: not ready at the first two clock edges after ui_in[6] falls, ready at the third"


def _switch_case(ctx, rng, frame_bytes, p, delay, tx_len, rs, rate, stop, early, pattern, gap, prev=None):
    """Decode A starts, `delay` clocks later the transmitter takes the pins,
    and at its end decode B of the same frame is chained with no rst_n.

    prev: None, and A starts with a rst_n pulse; or (symbols, output) of the
    decode that ran last, and A starts without one (CTRL[2]): the decoder then
    carries on from that decode, so A's bytes are those of the two frames as
    one stream, after the ones the last decode gave."""
    info, syms = make_frame(ctx, frame_bytes, p, rng)
    frame = vr.pack_symbols(syms)
    want = model_outputs(ctx, [syms])[0]
    no_rst_a = prev is not None
    want_a = model_outputs(ctx, [prev[0] + syms])[0][len(prev[1]):] if no_rst_a else want
    data = bytes(rng.randrange(256) for _ in range(tx_len))
    ref = cc.tx_reference(data, 1, 0, rs, rate, True)
    cfg = fd.tx_cfg(rate=rate, rs=rs, rand=1, first=1, chain=1, pattern=pattern, gap=gap)
    p_ = fd.Plan()
    h = ctx.fb.plan_tx(p_, data, cfg, delay=delay, stop=stop, n_cap=len(ref) + 8,
                       with_decode=(frame, no_rst_a), rx_cfg=(2 if early else 0))
    return p_, h, dict(want=want, want_a=want_a, syms=syms, ref=ref, data=data, stop=stop, delay=delay,
                       early=early, no_rst_a=no_rst_a, frame_bytes=frame_bytes, tx_len=tx_len, rs=rs,
                       rate=rate, pattern=pattern, gap=gap, p=p)


def _switch_verify(ctx, p_, h, c):
    r = ctx.fb.tx_result(p_, h)
    tag = (f"switch delay={c['delay']} stop={c['stop']} early={int(c['early'])} tx_len={c['tx_len']} rs={c['rs']} "
           f"rate={c['rate']} ready=0x{c['pattern']:02x} gap={c['gap']} frame={c['frame_bytes']}B p={c['p']} "
           f"no_rst_a={int(c['no_rst_a'])}")
    assert not r["wdog"] and not r["ovf"], f"{tag}: TX status 0x{r['status']:x}"
    assert r["chained"] and not r["tx_on"], f"{tag}: TX status 0x{r['status']:x}"
    # transmitter: complete, or a prefix if TX_STOP cut it
    if r["stopped"]:
        assert c["stop"], f"{tag}: stopped without TX_STOP"
        assert r["nsym"] <= len(c["ref"]), f"{tag}: {r['nsym']} symbols"
        expect_equal(r["cap"], c["ref"][:r["nsym"]], f"{tag}: TX symbols before the stop")
    else:
        assert r["nbytes"] == c["tx_len"], f"{tag}: chip took {r['nbytes']} bytes"
        expect_equal(r["cap"], c["ref"], f"{tag}: TX symbols")
    # decode A: what came out before transmit mode is a prefix of the answer
    split, out, want, want_a = r["split"], r["out"], c["want"], c["want_a"]
    assert not r["fc_status"] & fd.ST_ABORTED, f"{tag}: chained decode flagged as cut short"
    assert split <= len(want_a), f"{tag}: {split} bytes before transmit mode, frame gives {len(want_a)}"
    expect_equal(out[:split], want_a[:split], f"{tag}: decode cut short by transmit mode")
    # decode B: complete and correct, straight out of transmit mode
    expect_equal(out[split:], want, f"{tag}: decode after transmit mode")
    got = _post_m1(r["post"])
    assert got[:3] == M1_AFTER_TX, f"{tag}: ready/busy after ui_in[6] fell: {got}"
    # fourth edge: with byte_valid held the first byte went in on the third
    assert got[3] == ((0, 1, 1) if c["early"] else (1, 1, 0)), f"{tag}: fourth edge {got[3]}"
    return r


def check_switching(ctx, n_iter, salt="switch", batch=8, delays=None, frame_bytes=None):
    """Decode, transmit, decode with the hand-overs timed in hardware: the
    transmitter takes over a random (or given) number of clocks into a decode,
    runs a frame or is cut after a random number of clocks, and the next decode
    starts on the clock ui_in[6] falls. Checked: the bytes of the decode that
    was cut, every transmitted symbol, the whole decode after it, and the
    ready hold."""
    rng = ctx.rng(salt)
    done = cut = stopped = rs_runs = carried = 0
    it = 0
    prev = None              # (symbols, output bytes) of the last complete decode
    while it < n_iter:
        plans = []
        for _ in range(min(batch, n_iter - it)):
            fbytes = frame_bytes or rng.randint((ctx.d + ctx.m + 3) // 4 + 2, 96)
            dec_clocks = 12 + 4 * fbytes * (ctx.sym_period + 1)
            rs = int(rng.random() < 0.3)      # at K=7 the parity lives in the decoder's metric bank
            tx_len = 223 if rs else rng.choice((0, 1, 2, rng.randint(3, 60)))
            rate = rng.choice((0, 0, rng.randrange(5)))
            gap = rng.choice((0, 0, 2))
            pattern = rng.choice((0xFF, 0xFF, 0x6D))
            tx_clocks = 8 + (tx_len + 4 + 32 * rs) * (9 + gap) * (1 if pattern == 0xFF else 2)
            stop = rng.choice((0, 0, 1, 2, rng.randint(1, tx_clocks)))
            if delays is not None:
                delay = delays[it % len(delays)]
            else:
                delay = rng.choice((0, 1, rng.randint(0, 80), rng.randint(0, dec_clocks),
                                    rng.randint(0, dec_clocks), dec_clocks + 400))
            carry = prev is not None and rng.random() < 0.25
            plans.append(_switch_case(ctx, rng, fbytes, rng.choice((0.0, 0.03)), delay, tx_len, rs, rate,
                                      stop, rng.random() < 0.5, pattern, gap, prev=prev if carry else None))
            # decode B of this sequence is the last complete decode for the next one
            prev = (plans[-1][2]["syms"], plans[-1][2]["want"])
            it += 1
        for p_, h, c in plans:
            p_.run(ctx.fb.bus)
            r = _switch_verify(ctx, p_, h, c)
            done += 1
            cut += r["split"] < len(c["want_a"])
            stopped += r["stopped"]
            rs_runs += c["rs"]
            carried += c["no_rst_a"]
    return (f"{done} decode -> transmit -> decode sequences ({cut} decodes cut short, {stopped} transmit runs "
            f"cut by TX_STOP, {rs_runs} with RS parity in the shared metric bank, {carried} first decodes "
            f"carrying on without rst_n): all bytes and symbols right")


# =============================================================================
# BER tester
# =============================================================================
def ber_run(ctx, thresh, maxbits, seed, poll_s=0.5, timeout_s=3600, sleep=time.sleep, maxerrs=0):
    fb = ctx.fb
    fb.ber_start(thresh, maxbits=maxbits, maxerrs=maxerrs, seed=seed)
    t0 = time.monotonic()
    while True:
        sleep(poll_s)
        r = fb.ber_read()
        if r["finished"] and not r["running"]:
            return r
        if time.monotonic() - t0 > timeout_s:
            fb.ber_read(stop=True)
            raise AssertionError(f"BER run did not finish in {timeout_s} s")


def check_ber_clean(ctx, bits, sleep=time.sleep, poll_s=0.5):
    """No channel errors: no decoded errors, and the symbol period at speed."""
    r = ber_run(ctx, 0, bits, 0x1234, sleep=sleep, poll_s=poll_s)
    assert r["bits"] >= bits and r["errs"] == 0 and r["flips"] == 0, r
    per = r["cycles"] * r["lanes"] / r["bits"]
    lo, hi = ctx.sym_period, ctx.sym_period * (1 + 2.0 * ctx.d / (r["bits"] / r["lanes"])) + 0.01
    assert lo <= per <= hi, f"{per:.4f} clocks per decoded bit and lane, expected {ctx.sym_period}"
    return (f"{r['bits']:,} bits on {r['lanes']} lanes, 0 errors, {per:.3f} clocks per bit and lane "
            f"(design: {ctx.sym_period})")


def check_ber_golden(ctx, golden, sleep=time.sleep, poll_s=0.2):
    """Fixed seeds and stop counts: the five counters must equal the ones the
    RTL simulation of the same configuration produced, to the last bit."""
    n = 0
    for g in golden:
        r = ber_run(ctx, g["thresh"], g["maxbits"], g["seed"], sleep=sleep, poll_s=poll_s)
        for key in ("bits", "errs", "flips", "chbits", "cycles"):
            assert r[key] == g[key], (f"BER run thresh=0x{g['thresh']:08x} seed=0x{g['seed']:x} "
                                      f"maxbits={g['maxbits']}: {key} = {r[key]}, RTL simulation gave {g[key]}")
        n += 1
    return f"{n} runs: bits, errors, flips, channel bits and cycles equal the RTL simulation exactly"


def union_bound(ctx, p, extra=12):
    """Hard-decision union bound on the bit error rate at flip probability p."""
    import ber_theory as bt
    _, spec = bt.distance_spectrum(ctx.k, ctx.info["g0"], ctx.info["g1"], extra=extra)
    return sum(bd * bt._pd_hard(d, p) for d, bd in spec.items())


def check_ber_point(ctx, ref, bits, seed, sleep=time.sleep, poll_s=1.0, z_max=4.5):
    """One noise level at speed. ref: a point of ber_model.py's table (same
    threshold). Checked: the channel flips at the programmed rate, the decoder
    keeps the design's clocks per bit, and the error rate agrees with the
    bit-exact software model within the statistics of both counts."""
    r = ber_run(ctx, ref["thresh"], int(bits), seed, sleep=sleep, poll_s=poll_s)
    p = ref["thresh"] / 2 ** 32
    assert r["bits"] >= bits, r
    p_hw = r["flips"] / r["chbits"]
    tol = 6 * (p * (1 - p) / r["chbits"]) ** 0.5 + 1e-3 * p
    assert abs(p_hw - p) <= tol, f"channel flips {p_hw:.6f} of the code bits, programmed {p:.6f}"
    per = r["cycles"] * r["lanes"] / r["bits"]
    assert ctx.sym_period <= per <= ctx.sym_period * 1.001 + 2000 * r["lanes"] / r["bits"], \
        f"{per:.4f} clocks per decoded bit and lane, expected {ctx.sym_period}"
    ber = r["errs"] / r["bits"]
    disp = ref["dispersion"]
    out = {"p": p, "bits": r["bits"], "errs": r["errs"], "ber": ber, "model_ber": ref["ber"],
           "model_bits": ref["bits"], "clocks_per_bit": per, "seconds": r["cycles"] / 50e6}
    if ref["errs"] >= 200:
        # both counts have variance dispersion x mean (errors come in bursts)
        var = disp * ref["ber"] / ref["bits"] + disp * ref["ber"] / r["bits"]
        z = (ber - ref["ber"]) / var ** 0.5
        out["z"] = z
        assert abs(z) <= z_max, (f"p={p:.4f}: board BER {ber:.4e} ({r['errs']} errors in {r['bits']:.3g} bits), "
                                 f"model {ref['ber']:.4e}: {z:+.1f} standard deviations apart")
    else:
        # too few model errors for a tight comparison: the union bound limits
        # the error rate from above (the model must stay below it too)
        ub = union_bound(ctx, p)
        out["union_bound"] = ub
        assert ber <= 1.3 * ub, f"p={p:.4f}: board BER {ber:.3e} above the union bound {ub:.3e}"
        lo = (ref["errs"] - 6 * (disp * max(ref["errs"], 1)) ** 0.5 - 6) / ref["bits"]
        hi = (ref["errs"] + 6 * (disp * max(ref["errs"], 1)) ** 0.5 + 6) / ref["bits"]
        assert lo <= ber <= hi, f"p={p:.4f}: board BER {ber:.3e}, model {ref['ber']:.3e} ({ref['errs']} errors)"
    return out
