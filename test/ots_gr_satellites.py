#!/usr/bin/env python3
"""Decode the CCSDS TX symbols dumped by test_ccsds.py (CCSDS_DUMP=<dir>) with
gr-satellites' stock CCSDS deframer (ASM sync, Viterbi 'CCSDS' = polys [79, -109],
descrambler). Usage: ots_gr_satellites.py <dir> [conv] [sign] [channel_ber]
Needs: apt install gnuradio gr-satellites (run with /usr/bin/python3)."""
import sys, os, inspect
import numpy as np
from gnuradio import gr, blocks
import pmt
from satellites.components.deframers import ccsds_concatenated_deframer

d = sys.argv[1]
conv = sys.argv[2] if len(sys.argv) > 2 else "CCSDS"
syms = np.frombuffer(open(os.path.join(d, "symbols.bin"), "rb").read(), dtype=np.uint8)
frames = open(os.path.join(d, "frames.bin"), "rb").read()
FR = 223
want = [frames[i:i + FR] for i in range(0, len(frames), FR)]

sign = float(sys.argv[3]) if len(sys.argv) > 3 else 1.0
soft = sign * (syms.astype(np.float32) * 2 - 1)   # bit 1 -> +sign
ber = float(sys.argv[4]) if len(sys.argv) > 4 else 0.0
flip = np.random.default_rng(1).random(len(soft)) < ber
soft[flip] *= -1
print(f'injected {int(flip.sum())} channel bit errors ({ber:.1%})')
soft = np.concatenate([soft, np.zeros(4000, np.float32)])  # flush the decoder

tb = gr.top_block()
src = blocks.vector_source_f(soft.tolist(), False)
dfr = ccsds_concatenated_deframer(frame_size=FR, rs_en=False, scrambler="CCSDS",
                                  convolutional=conv, syncword_threshold=4)
dbg = blocks.message_debug()
tb.connect(src, dfr)
tb.msg_connect((dfr, "out"), (dbg, "store"))
tb.start(); tb.wait()
import time; time.sleep(2)
got = [bytes(pmt.u8vector_elements(pmt.cdr(dbg.get_message(i)))) for i in range(dbg.num_messages())]
ok = sum(1 for g in got if g in want)
print(f"sign={sign:+.0f} convolutional={conv!r}: decoded {len(got)} frames, {ok}/{len(want)} match the payload sent")
