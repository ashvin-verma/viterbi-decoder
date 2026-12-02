#!/usr/bin/env python3
"""Decode the chip's punctured CCSDS stream with off-the-shelf blocks only:
GNU Radio's fec.depuncture_bb (erasures back in) -> gr-satellites
ccsds_concatenated_deframer(convolutional='CCSDS uninverted').

Usage (system Python with GNU Radio + gr-satellites):
    ots_punctured.py <dir> <rate code 1..4> [channel_ber]
<dir> holds symbols.bin (one byte per channel bit, time order) and frames.bin
(the 223-byte payloads), as written by test_ccsds.py with CCSDS_DUMP set.
"""
import sys
import time

import numpy as np
import pmt
from gnuradio import blocks, fec, gr
from satellites.components.deframers import ccsds_concatenated_deframer

# CCSDS 131.0-B-5 table 3-1, (C1 row, C2 row)
PATTERNS = {1: ("10", "11"), 2: ("101", "110"), 3: ("10101", "11010"),
            4: ("1000101", "1111010")}

d, code = sys.argv[1], int(sys.argv[2])
ber = float(sys.argv[3]) if len(sys.argv) > 3 else 0.0
c1, c2 = PATTERNS[code]
# GNU Radio puncture pattern: one bit per symbol of the rate-1/2 stream
# (C1(1) C2(1) C1(2) ...), first symbol in the most significant bit.
pat = "".join(a + b for a, b in zip(c1, c2))
puncsize, puncpat = len(pat), int(pat, 2)

bits = np.frombuffer(open(f"{d}/symbols.bin", "rb").read(), dtype=np.uint8).copy()
want = open(f"{d}/frames.bin", "rb").read()
want = [want[i:i + 223] for i in range(0, len(want), 223)]
rng = np.random.default_rng(1)
flip = rng.random(len(bits)) < ber
bits ^= flip.astype(np.uint8)
print(f"rate code {code} pattern {pat}: {len(bits)} channel bits, "
      f"injected {int(flip.sum())} errors ({100 * ber:.1f}%)")

# Hard symbols as bytes 0 / 255, erasures 128; then soft floats in [-1, 1].
soft_b = (bits.astype(np.uint8) * 255).tolist() + [128] * (4 * puncsize)
tb = gr.top_block()
src = blocks.vector_source_b(soft_b, False)
dep = fec.depuncture_bb(puncsize, puncpat, 0, 128)
tof = blocks.uchar_to_float()
sc = blocks.add_const_ff(-128.0)
mul = blocks.multiply_const_ff(1 / 127.0)
dfr = ccsds_concatenated_deframer(frame_size=223, rs_en=False, scrambler="CCSDS",
                                  convolutional="CCSDS uninverted", syncword_threshold=4)
dbg = blocks.message_debug()

# depunctured stream first, then padding: run the first part into a sink, then
# feed the concatenation as one vector source (simplest ordered concat).
sink = blocks.vector_sink_f()
tb.connect(src, dep, tof, sc, mul, sink)
tb.run()
stream = list(sink.data()) + [0.0] * 200000

tb = gr.top_block()
src2 = blocks.vector_source_f(stream, False)
tb.connect(src2, dfr)
tb.msg_connect((dfr, "out"), (dbg, "store"))
tb.start()
deadline, last, stable = time.time() + 60, -1, 0
while time.time() < deadline and stable < 20:
    n = dbg.num_messages()
    stable = stable + 1 if n == last else 0
    last = n
    if n >= len(want):
        break
    time.sleep(0.25)
tb.stop(); tb.wait()
got = [bytes(pmt.u8vector_elements(pmt.cdr(dbg.get_message(i)))) for i in range(dbg.num_messages())]
ok = sum(g in want for g in got)
print(f"rate {['', '2/3', '3/4', '5/6', '7/8'][code]}: decoded {len(got)} frames, "
      f"{ok}/{len(want)} match the payload sent")
sys.exit(0 if ok == len(want) or ber > 0 else 1)
