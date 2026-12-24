<!---

This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.

You can also include images in this folder and reference them in the markdown. Each image must be less than
512 kb in size, and the combined size of all images must be less than 1 MB.
-->

## How it works

Voyager 1 and 2 protect their telemetry with a K=7, rate-1/2 convolutional code with generators 171/133 (octal). The spacecraft only encode; Viterbi decoders at NASA's Deep Space Network decode on the ground. For the Uranus and Neptune encounters, Voyager 2 added a Reed-Solomon (255,223) outer code, and CCSDS later standardised that pairing.

This chip holds both ends of such a link:

- a **soft-decision Viterbi decoder** for Voyager's K=7 code, which CCSDS, Wi-Fi (802.11a/g) and DVB-S also use, with the CCSDS punctured rates 2/3 to 7/8 on the receive side;
- a **CCSDS telemetry transmitter**: attached sync marker, pseudo-randomizer, Reed-Solomon (255,223), and the same convolutional code with optional puncturing;
- a **self-test** that runs the decoder on its own test stream and shows pass or fail on a pin.

`ui_in[7]` selects the decoder interface: 0 = raw symbols, 1 = byte batch. `ui_in[6]` = 1 switches to the transmitter.

This is the second version of the design. The first, with a hard-decision decoder, went to the GF180 shuttle in December 2026.

### Decoder

- 64 states, 3-bit soft input (a hard bit and a 2-bit doubt per code bit), decision depth 39 symbols.
- One add-compare-select unit does one butterfly (two states) per clock: 34 clocks per received symbol, and each symbol yields one decoded bit. That is 490 kbit/s at 16.7 MHz (GF180 build) and 1.47 Mbit/s at 50 MHz (Sky130 build), the clocks both builds are signed off at.
- The path metrics are kept in latches, one copy, updated in place: each butterfly overwrites the two metrics it read. Metrics are 4 bits, normalised every symbol, so streams can run without limit. A metric that would pass 15 is held at 15 (see Soft input for what that costs).
- The survivor decisions of 33 symbols are stored in latches, 56 bits a symbol: the two decisions of a butterfly take only three of four values, and three butterflies share 5 bits. The traceback of a symbol runs while the next one is swept.
- Decoded bits come out in order: output bit k is information bit k.
- After reset, the first bit comes out after 39 symbols, and N symbols give N - 38 bits. The last of them is out 68 clocks after the last symbol was taken. To push out the last bits of a frame, send 38 extra symbols after it.

**Soft input.** For each code bit the host gives the hard decision and a doubt: 0 = sure, 1, 2, 3 = no idea (an erasure). A disagreeing bit costs 3 - doubt. With a received sample y scaled so that the noiseless signal is +1 or -1, doubt = 3 - min(round(|y| / 0.4), 3) is close to the best 3-bit quantiser. In simulation of this decoder, soft input needs about 4.5 dB Eb/N0 for a bit error rate of 1e-5, against about 6.5 dB for the hard-decision first version. For hard decisions, give every bit a doubt of 1 (`uio[3:0]` = 0101).

**Metric saturation.** A metric held at 15 can change the output only when the errors of one error event add up to 15 or more, counting 3 - doubt for each wrong bit: five confidently wrong bits, more than the code corrects anyway. This is proved. In 9e9 simulated symbols on a noisy channel (0 to 5 dB), no output bit differed from a decoder with unbounded metrics. If no doubt is ever 0, and at every punctured rate, saturation never changes an output bit. Hard decisions with doubt 1 therefore decode exactly as with unbounded metrics. With doubt 0 they would give 0.1 to 0.4 % more bit errors.

**Symbol format.** Each received symbol is two bits:

- C1 = CCSDS G1 (171): u(n) ^ u(n-1) ^ u(n-2) ^ u(n-3) ^ u(n-6);
- C2 = CCSDS G2 (133): u(n) ^ u(n-2) ^ u(n-3) ^ u(n-5) ^ u(n-6);
- u(n) is the newest input bit. The encoder starts from the all-zero state.

CCSDS sends C2 inverted at rate 1/2. The receive option "C2 inverted" undoes that on chip, so this chip's own transmitter output, or any CCSDS rate-1/2 stream, decodes directly.
- **NASA-DSN (Voyager) convention:** same polynomials, but it sends 133 inverted first. Swap the two symbols and set "C2 inverted".
- **libfec** (`sr = (sr << 1) | bit`) uses the masks 0x4f (V27POLYB) and 0x6d (V27POLYA).
- **RTL parameters:** the decoder counts tap i as the input i symbols ago, so the RTL writes the generators as `G0_OCT = 'o117` and `G1_OCT = 'o155`.

**force_state0** (`ui_in[3]`, decoder modes): while high, traceback starts from state 0 instead of the best-metric state. Use it only at the end of a frame that ends in 6 zero tail bits: raise it once the last tail symbol has been taken, keep it high while the flush symbols go in, and drop it before the next frame starts. Do not hold it high during a frame: every decision then starts from a state that is not the best one, which costs about 5 dB at rate 1/2 and more at the punctured rates (at 5/6 and 7/8 decisions can be wrong with no noise at all).

**Metric growth** (`uo_out[7:6]`): how much the best path metric grew in the last symbol, 0 to 3, held for a symbol time. It is 0 on a clean stream and grows with the noise: a link-quality signal for the host. A disagreeing bit adds 3 - doubt to it (2 for hard bits sent with doubt 1).

#### Receive options

The decoder reads its options from `uio[7:4]` on every clock while the receive path is held in reset: while `rst_n` is low or `ui_in[6]` is high, and for two clocks after. Hold them until ready (`uo_out[2]`, or `uo_out[0]` in Mode 1) rises; after that `uio` is free for data.

| Pin | Option |
|---|---|
| `uio[6:4]` | rate code: 0 = 1/2, 1 = 2/3, 2 = 3/4, 3 = 5/6, 4 = 7/8 (CCSDS 131.0-B table 3-1); 5 and 6 = 1/2; 7 = self-test |
| `uio[7]` | C2 inverted (CCSDS rate 1/2) |

**Punctured rates.** At rate 2/3 and above some bit times carry only one channel symbol. Give it on the upper pin (`ui_in[2]`, doubt on `uio[3:2]`); the other symbol of that bit time is ignored. The puncture pattern starts at the first symbol after reset. A receiver that does not know the phase can try each one: the metric growth output stays lowest for the right one. Punctured codes want a longer decision depth than rate 1/2. With 39 symbols, simulation gives these losses against a very long traceback at a bit error rate of 1e-5: none at rate 1/2, 0.13 dB at 2/3, 0.3 dB at 3/4, 0.7 dB at 5/6 and 1.4 dB at 7/8.

#### Mode 0: raw symbols (`ui_in[7]` = 0)

| Pin | Function |
|---|---|
| `ui_in[2]` | C1, or the one symbol of a punctured bit time |
| `ui_in[1]` | C2 |
| `uio[3:2]` | doubt of `ui_in[2]` (0 = sure ... 3 = erased) |
| `uio[1:0]` | doubt of `ui_in[1]` |
| `ui_in[0]` | symbol valid; taken on a rising clock edge while `uo_out[2]` is high |
| `uo_out[2]` | rx_sym_ready |
| `uo_out[0]` | decoded bit valid (one-cycle pulse) |
| `uo_out[1]` | decoded bit |
| `uo_out[7:6]` | metric growth of the last symbol |

#### Mode 1: byte batch (`ui_in[7]` = 1)

Hard decisions only, fed to the decoder with a doubt of 1; the receive options apply as in Mode 0.

**Input.**
- Each input byte on `uio[7:0]` carries 4 symbols {C1, C2}. The first in time is in bits [1:0], then [3:2], [5:4] and [7:6]. In a punctured bit time the one symbol goes in the upper bit of its pair.
- Pulse `ui_in[0]` (byte valid) for one clock while `uo_out[0]` (byte_in_ready) is high.

**Output.**
- Decoded bits are packed 8 to a byte, LSB first (bit 0 is the earliest).
- `uo_out[1]` (byte_out_valid, also on `uo_out[4]` as done) goes high when a byte is ready. To read it:
  1. Raise `ui_in[5]` (read_en) so that the chip drives `uio`.
  2. Read `uio[7:0]`.
  3. Pulse `ui_in[4]` (read_ack).
  4. Drop read_en before writing the next input byte.
- The packer holds one byte. Read it before the next 8 bits are decoded (about 270 clocks).
- `uo_out[3]` is busy.

#### Self-test (rate code 7)

The chip feeds its decoder from its own source: a PRBS-15 stream (b(n) = b(n-14) ^ b(n-15)) through the convolutional encoder. A checker tests every decoded bit against the same recurrence.
- The host only paces it: hold `ui_in[0]` high (or pulse it), with `ui_in[7]` = 0.
- `ui_in[2:1]` flip C1 and C2 on their way to the decoder, to show errors being corrected. `uio[3:0]` give doubts as in Mode 0.
- `uo_out[5]` = pass: high after 1023 decoded bits without a mismatch, until the first one. `uo_out[3]` = fail, sticky until reset. `uo_out[4]` pulses on each mismatch. Decoded bits also come out on `uo_out[1:0]` as in Mode 0.
- With clean input, pass rises about 36,000 clocks after reset (2.1 ms at 16.7 MHz). A flip lands on a symbol when it is high at the clock edge that takes the symbol. A few flipped bits spread out are corrected and pass stays high; a burst fails.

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
- With Reed-Solomon on, the chip takes at most one data byte per 34 clocks, and byte_in_ready stays low during the parity.

**Output.** One bit time per transfer.
- `uo_out[1]` = symbol valid; the host accepts with `ui_in[4]` (symbol ready).
- At rate 1/2: `uo_out[3]` = G1 (171) and `uo_out[2]` = G2 (133), inverted as CCSDS specifies.
- At punctured rates, `uo_out[3:2]` = {C1, C2}, not inverted. When a bit time sends only one channel symbol, `uo_out[5]` is high and that symbol is on `uo_out[3]`.
- `uo_out[4]` marks the first symbol of each sync marker.
- The convolutional encoder state runs on across frames.

**Shared hardware.** The transmitter keeps its Reed-Solomon parity in the decoder's path-metric memory. So the receive path is held in reset while `ui_in[6]` is high, and a decode does not carry on across transmit mode.
- After `ui_in[6]` falls, the receive path restarts as after `rst_n`, and reads its options from `uio[7:4]` until it shows ready (see Receive options): put them there when dropping `ui_in[6]`.

### Pin timing

Measured on the routed designs (static timing, at the project pins, before the Tiny Tapeout multiplexer):

| | GF180, 60 ns clock | Sky130, 20 ns clock |
|---|---|---|
| Inputs: setup before the rising clock edge (slow corner) | 19 ns | 6 ns |
| Inputs: hold after the rising edge (fast corner) | 0.4 ns | 0.9 ns |
| Outputs: settled after the rising edge (slow corner) | 20 ns | 7 ns |
| Outputs: unchanged after the rising edge (fast corner) | 2 ns | 0.8 ns |
| Input to output, combinational (slow corner) | 13 ns | 4 ns |

- Both builds meet timing at every corner at these clocks; at the typical corner (25 C) the GF180 build has 19 ns of setup margin and the Sky130 build 6 ns.
- The inputs have no synchronizers. Change them on the falling clock edge, and sample the outputs just before the next rising edge; add the multiplexer's delay to the figures above.
- **Reset:** after `rst_n` rises, as after `ui_in[6]` falls, the receive path stays in reset for two more rising edges and shows not-ready. Wait for ready before sending.
- **Transmitter reset:** the transmitter resets, and latches the rate code from `uio[2:0]`, on rising clock edges while `ui_in[6]` is low or `rst_n` is low. Give it at least one rising edge in that state before raising `ui_in[6]`. A reset pulse with the clock stopped does not reach it.

## How to test

All interfaces are plain valid/ready handshakes on the TT pins. A microcontroller (such as the RP2040 on the TT demo board) or an FPGA can drive them.

**Self-test first.** It needs no data.
1. Set `uio[6:4]` = 7 (rate code 7), `ui_in` = 0, and pulse `rst_n` low.
2. Wait for `uo_out[2]` (ready), then raise `ui_in[0]` and leave it high.
3. After about 36,000 clocks `uo_out[5]` (pass) rises and `uo_out[3]` (fail) stays low.
4. Raise `ui_in[2]` for 34 clocks (one symbol time) about once every 40 symbols: each time one code bit is flipped, the decoder corrects it, `uo_out[4]` stays quiet and pass stays high. Raise `ui_in[2:1]` together for about 500 clocks (14 symbols): that burst is too long to correct, and fail rises.

**Decoder, Mode 0.**
1. Set `ui_in[7:6]` = 00 and the receive options on `uio[7:4]` (0 for rate 1/2, C2 not inverted), and pulse `rst_n` low. Keep the options until `uo_out[2]` rises.
2. Encode some bits with the convolutional encoder described above, and append 6 zero tail bits.
3. For each symbol: wait for `uo_out[2]`, put the symbol on `ui_in[2:1]` and its doubts on `uio[3:0]` (0101 for hard decisions), and raise `ui_in[0]` for one clock.
4. Send 38 zero symbols to flush.
5. Record `uo_out[1]` on every clock where `uo_out[0]` is high, until 68 clocks after the last symbol was taken. The bits match the input.
6. Flip a few coded bits, at most a couple in any 30-symbol window: they are corrected. Mark a flipped bit with doubt 3 (an erasure), and about twice as many can be corrected.

**Decoder, Mode 1.** Same stream, packed 4 symbols per byte as above. Write bytes when byte_in_ready is high; read output bytes with read_en / read_ack. If the frame ends in 6 zero tail bits, raise `ui_in[3]` once they have been written and keep it high while the flush bytes go in, so that the last tracebacks start from state 0 (see force_state0); keep it low during the frame itself.

**Transmitter.**
1. Set the rate code on `uio[2:0]`, then raise `ui_in[6]` with the options chosen.
2. Send a frame (223 bytes if Reed-Solomon is on), first byte flagged with `ui_in[1]`.
3. Collect symbols with `ui_in[4]` held high.
4. Compare with a software CCSDS encoder, such as gr-satellites. The repository's cocotb tests (`test/test_ccsds.py`) do exactly this, Reed-Solomon vectors included.

**Loopback.** The captured transmitter output can be fed back to the decoder in Mode 0 at the same rate, with "C2 inverted" set for rate 1/2, then the randomizer undone in software. Capture first, then switch modes: the chip transmits and decodes at different times.

## External hardware

None required beyond a host to drive the pins: the TT demo board's RP2040, or an FPGA. The repository includes a PYNQ-Z2 (Zynq) bridge and a web demo for the decoder.
