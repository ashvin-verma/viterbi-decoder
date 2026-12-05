<!---

This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.

You can also include images in this folder and reference them in the markdown. Each image must be less than
512 kb in size, and the combined size of all images must be less than 1 MB.
-->

## How it works

Voyager 1 and 2 protect their telemetry with a K=7, rate-1/2 convolutional code with generators 171/133 (octal). The spacecraft only encode; Viterbi decoders at NASA's Deep Space Network decode on the ground. For the Uranus and Neptune encounters, Voyager 2 added a Reed-Solomon (255,223) outer code, and CCSDS later standardised that pairing.

This chip holds both ends of such a link, in two halves that share one 2x2 tile:

- a **Viterbi decoder** for Voyager's K=7 code, which CCSDS, Wi-Fi (802.11a/g) and DVB-S also use;
- a **CCSDS telemetry transmitter**: attached sync marker, pseudo-randomizer, Reed-Solomon (255,223), and the same convolutional code with optional puncturing.

`ui_in[7]` selects the decoder interface: 0 = raw symbols, 1 = byte batch. `ui_in[6]` = 1 switches to the transmitter.

### Decoder

- 64 states, hard decision, traceback depth D = 32.
- The add-compare-select unit sweeps all 64 states one at a time. It needs 68 clock cycles per received symbol, and each symbol yields one decoded bit. At 14.3 MHz that is about 210 kbit/s.
- The traceback of a symbol runs while the next symbol is swept. The decoder is ready for the next symbol 68 clocks after it took one. That symbol's decoded bit comes out 26 clocks later, 94 clocks after the symbol was taken, and `uo_out[1]` holds it until the next bit. So ready does not mean that the last bit is out: wait for the bit, not for ready, before a reset or transmit mode.
- Path metrics are 4 bits wide and normalized every symbol. They never saturate, so streams can run without limit.
- The 26 x 64 survivor bits are stored in latches. The path-metric banks are clock-gated.
- Decoded bits come out in order: output bit k is information bit k.
- After reset, output starts once the decoder has seen about D symbols. To push out the last bits of a frame, send D - 1 = 31 extra zero symbols after it.

**Symbol format.** Each received symbol is two hard bits:

- `sym[1]` = c0 = CCSDS G1 (171): u(n) ^ u(n-1) ^ u(n-2) ^ u(n-3) ^ u(n-6);
- `sym[0]` = c1 = CCSDS G2 (133): u(n) ^ u(n-2) ^ u(n-3) ^ u(n-5) ^ u(n-6), not inverted;
- u(n) is the newest input bit. The encoder starts from the all-zero state.

This is the code a CCSDS transmitter sends, including this chip's own transmitter, so its rate-1/2 output decodes directly once G2 is un-inverted.
- **NASA-DSN (Voyager) convention:** same polynomials, but it sends 133 inverted first. Swap the two symbols and undo the inversion.
- **libfec** (`sr = (sr << 1) | bit`) uses the masks 0x4f (V27POLYB) and 0x6d (V27POLYA).
- **RTL parameters:** the decoder counts tap i as the input i symbols ago, so `project.v` writes the generators as `G0_OCT = 'o117` and `G1_OCT = 'o155`.

**force_state0** (`ui_in[3]`, decoder modes): while high, traceback starts from state 0 instead of the best-metric state. Hold it high while flushing a frame that ends in 6 zero tail bits.

#### Mode 0: raw symbols (`ui_in[7]` = 0)

| Pin | Function |
|---|---|
| `ui_in[2:1]` | symbol {c0, c1} |
| `ui_in[0]` | symbol valid; taken on a rising clock edge while `uo_out[2]` is high |
| `uo_out[2]` | rx_sym_ready |
| `uo_out[0]` | decoded bit valid (one-cycle pulse) |
| `uo_out[1]` | decoded bit |

#### Mode 1: byte batch (`ui_in[7]` = 1)

**Input.**
- Each input byte on `uio[7:0]` carries 4 symbols. The first in time is in bits [1:0], then [3:2], [5:4] and [7:6].
- Pulse `ui_in[0]` (byte valid) for one clock while `uo_out[0]` (byte_in_ready) is high.

**Output.**
- Decoded bits are packed 8 to a byte, LSB first (bit 0 is the earliest).
- `uo_out[1]` (byte_out_valid, also on `uo_out[4]` as done) goes high when a byte is ready. To read it:
  1. Raise `ui_in[5]` (read_en) so that the chip drives `uio`.
  2. Read `uio[7:0]`.
  3. Pulse `ui_in[4]` (read_ack).
  4. Drop read_en before writing the next input byte.
- The packer holds one byte. Read it before the next 8 bits are decoded (about 540 clocks).
- `uo_out[3]` is busy.

### Transmitter (`ui_in[6]` = 1)

**Configuration.**
- Pick the convolutional code rate on `uio[2:0]` while `ui_in[6]` is still low (with read_en low): 0 = 1/2, 1 = 2/3, 2 = 3/4, 3 = 5/6, 4 = 7/8. These are the punctured codes of CCSDS 131.0-B table 3-1.
- Then raise `ui_in[6]`, and keep these static:

| Pin | Option |
|---|---|
| `ui_in[2]` | randomizer on (x^8+x^7+x^5+x^3+1, reseeded each frame) |
| `ui_in[3]` | Reed-Solomon (255,223) on: frames must be exactly 223 bytes; 32 parity bytes (E=16, interleave depth 1, dual basis) follow automatically |
| `ui_in[5]` | bypass the convolutional encoder (`uo_out[3]` = the raw bit, `uo_out[2]` = 0) |

**Input.** Data bytes go in on `uio[7:0]`, MSB first on air.
- `ui_in[0]` = byte valid; a byte is taken on a clock edge while `uo_out[0]` (byte_in_ready) is high.
- Flag the first byte of each frame with `ui_in[1]`. The sync marker 0x1ACFFC1D is sent ahead of it, not randomized.
- During the Reed-Solomon parity, byte_in_ready stays low.

**Output.** One bit time per transfer.
- `uo_out[1]` = symbol valid; the host accepts with `ui_in[4]` (symbol ready).
- At rate 1/2: `uo_out[3]` = G1 (171) and `uo_out[2]` = G2 (133), inverted as CCSDS specifies.
- At punctured rates, `uo_out[3:2]` = {C1, C2}, not inverted. When a bit time sends only one channel symbol, `uo_out[5]` is high and that symbol is on `uo_out[3]`.
- `uo_out[4]` marks the first symbol of each sync marker.
- The convolutional encoder state runs on across frames.

**Shared hardware.** The transmitter keeps its Reed-Solomon parity in one of the decoder's path-metric banks. So the decoder, unpacker and packer are held in reset while `ui_in[6]` is high, and a decode does not carry on across transmit mode.
- After `ui_in[6]` falls, the receive path restarts as after `rst_n`.
- It shows not-ready (and busy in Mode 1) for two more clock edges, so a host must wait for ready before sending.

### Pin timing

- **Inputs:** the inputs have no synchronizers. Change them on the falling clock edge, or at least 5 ns after the rising edge and at least 15 ns before the next one.
- **Outputs:** they settle up to about 25 ns after the rising clock edge (slow corner, at the project pins; add the TT mux delay). Sample them just before the next rising edge.
- **Reset:** after `rst_n` rises, as after `ui_in[6]` falls, the receive path stays in reset for two more rising edges and shows not-ready. Wait for ready (`uo_out[2]`, or `uo_out[0]` in Mode 1) before sending.
- **Transmitter reset:** the transmitter resets, and latches the rate code from `uio[2:0]`, on rising clock edges while `ui_in[6]` is low or `rst_n` is low. Give it at least one rising edge in that state before raising `ui_in[6]`. A reset pulse with the clock stopped does not reach it.
- **Supply:** the core runs from 3.3 V.

## How to test

All interfaces are plain valid/ready handshakes on the TT pins. A microcontroller (such as the RP2040 on the TT demo board) or an FPGA can drive them at any clock up to 14.3 MHz.

**Decoder, Mode 0.**
1. Set `ui_in[7:6]` = 00 and pulse `rst_n` low.
2. Encode some bits with the convolutional encoder described above, and append 6 zero tail bits.
3. For each symbol: wait for `uo_out[2]`, put the symbol on `ui_in[2:1]`, and raise `ui_in[0]` for one clock.
4. Send 31 zero symbols to flush.
5. Record `uo_out[1]` on every clock where `uo_out[0]` is high, until 94 clocks after the last symbol was taken. The bits match the input.
6. Flip a few coded bits, at most a couple in any 30-symbol window: they are corrected.

**Decoder, Mode 1.** Same stream, packed 4 symbols per byte as above. Write bytes when byte_in_ready is high; read output bytes with read_en / read_ack. Hold `ui_in[3]` high for the frame so that the tail-terminated traceback starts from state 0.

**Transmitter.**
1. Set the rate code on `uio[2:0]`, then raise `ui_in[6]` with the options chosen.
2. Send a frame (223 bytes if Reed-Solomon is on), first byte flagged with `ui_in[1]`.
3. Collect symbols with `ui_in[4]` held high.
4. Compare with a software CCSDS encoder, such as gr-satellites. The repository's cocotb tests (`test/test_ccsds.py`) do exactly this, Reed-Solomon vectors included.

**Loopback.** At rate 1/2 the captured transmitter output can be fed back to the decoder in Mode 0. Invert G2, so that `ui_in[2]` = `uo_out[3]` and `ui_in[1]` = NOT `uo_out[2]`, then undo the randomizer in software. Capture first, then switch modes: the chip transmits and decodes at different times.

## External hardware

None required beyond a host to drive the pins: the TT demo board's RP2040, or an FPGA. The repository includes a PYNQ-Z2 (Zynq) bridge and a web demo for the decoder.
