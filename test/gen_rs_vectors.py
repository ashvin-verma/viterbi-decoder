#!/usr/bin/env python3
"""Generate CCSDS RS(255,223) golden codewords with gr-satellites' stock
encoder (satellites.encode_rs, dual basis, interleave 1; libfec underneath)
and write test/ccsds_rs_vectors.json for test_ccsds.py.

Run with the system Python that has GNU Radio + gr-satellites:
    /usr/bin/python3 gen_rs_vectors.py [out.json]
"""
import json
import random
import sys
import time

import pmt
import satellites
from gnuradio import blocks, gr

FRAMES = 6
out_path = sys.argv[1] if len(sys.argv) > 1 else "ccsds_rs_vectors.json"

rng = random.Random(255223)
payloads = [bytes(rng.randrange(256) for _ in range(223)) for _ in range(FRAMES - 2)]
payloads += [bytes(223), bytes([0xFF] * 223)]  # all-zero and all-ones frames

tb = gr.top_block()
enc = satellites.encode_rs(True, 1)  # dual_basis=True, interleave=1
dbg = blocks.message_debug()
tb.msg_connect((enc, "out"), (dbg, "store"))
tb.start()
for p in payloads:
    enc.to_basic_block()._post(pmt.intern("in"),
                               pmt.cons(pmt.PMT_NIL, pmt.init_u8vector(len(p), list(p))))
deadline = time.time() + 10
while dbg.num_messages() < len(payloads) and time.time() < deadline:
    time.sleep(0.05)
tb.stop()
tb.wait()

codewords = [bytes(pmt.u8vector_elements(pmt.cdr(dbg.get_message(i))))
             for i in range(dbg.num_messages())]
assert len(codewords) == len(payloads), f"got {len(codewords)} of {len(payloads)} codewords"
for p, c in zip(payloads, codewords):
    assert len(c) == 255 and c[:223] == p, "encode_rs output is not systematic 255 bytes"

json.dump({
    "source": "gr-satellites satellites.encode_rs(dual_basis=True, interleave=1)",
    "codewords": [c.hex() for c in codewords],
}, open(out_path, "w"), indent=1)
print(f"wrote {len(codewords)} codewords to {out_path}")
