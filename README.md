![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# Voyager-code Viterbi decoder + CCSDS transmitter

Voyager 1 and 2, launched in 1977, protect the data they send home with a K=7, rate-1/2 convolutional code with generators 171/133 (octal). For the Uranus and Neptune encounters, Voyager 2 also wrapped its data in a Reed-Solomon (255,223) outer code. The spacecraft only encode; the decoding is done on the ground, by Viterbi decoders at NASA's Deep Space Network.

This project puts both ends of that link on one small chip:

- a **Viterbi decoder** for Voyager's K=7 code;
- a **transmitter** for the CCSDS telemetry format that grew out of it: sync marker, randomizer, Reed-Solomon (255,223), the same convolutional code, and optional puncturing.

It is a 2x2-tile design for the Tiny Tapeout GF180 shuttle. The same RTL also runs on an FPGA.

## Tiny Tapeout (GF180)

The top module is `tt_um_ashvin_viterbi`. Pinout, handshakes, pin timing and the test procedure are in the datasheet: **[docs/info.md](docs/info.md)**.

| | |
|---|---|
| Process / tile | GF180MCU (gf180mcuD), 3.3 V, 2x2 tiles (711 x 325 µm) |
| Clock | 14.3 MHz (70 ns) |
| Decoder | K=7, 64 states, hard decision, traceback depth 32 |
| Throughput | 68 clocks per decoded bit, about 210 kbit/s |
| Decoder interfaces | Mode 0: one symbol per handshake. Mode 1: byte batch, 4 symbols in and 8 bits out per byte |
| Transmitter | ASM 0x1ACFFC1D, randomizer, RS(255,223) (E=16, I=1, dual basis), convolutional code at rate 1/2, 2/3, 3/4, 5/6 or 7/8 |
| Signoff | 176.6k µm² of standard cells (79% utilization), 6,859 cells. Setup slack +21.2 ns (worst corner, ss 125 °C 3.0 V), hold slack +0.13 ns (ff −40 °C 3.6 V). 0 DRC, LVS and antenna errors. About 9.4 mW estimated |

![Placed cells of the 2x2 tile, coloured by block](docs/chip_blocks.png)

The right 60% of the tile is the survivor memory. The path-metric banks run up the left edge, and the transmitter sits above them.

### GF180-specific choices

- **Survivor bits are `mux2_2` cells with the output fed back to an input.** At 32.9 µm² against 43.9 µm² for the library latch `latq_1`, this saves 18k µm² over the 1,664 bits. That is the room the transmitter needed to share the 2x2 tile (`mux2_1` is on the PDK's DRC-exclude list). The timer sees a loop rather than a latch, so the write timing is safe by construction; `src/survivor_latch.v` explains why.
- **Clock-gated path-metric banks.** GF180's integrated clock gate (`icgtp`) gates the two metric banks, so they are plain shift registers. None of the 512 metric bits needs a hold mux.
- **The clock is set by the slow corner.** GF180 is slow at ss, 125 °C and 3.0 V. A 70 ns period leaves +21 ns of setup slack there, and setup is signed off at every corner, not only at typical.
- **No delay cells in timing repair.** LibreLane 3 picked GF180 `dly*` cells, 4–5 ns each at the slow corner, as fanout buffers, so they are excluded.
- **Fanout 32, no slew margin.** Each survivor read select and data bit drives one load in each of the 26 rows. Default repair spent about 3k buffers, 13% of the area, on those nets.
- **Hold.** Timing repair also runs at the fast corner, clock-tree levels are balanced across the clock gates, and the hold margin is 0.15 ns. The +0.13 ns worst hold already includes 0.25 ns of clock uncertainty.
- **Area-first synthesis** (`AREA 2`); setup slack is ample at 70 ns.

## Viterbi decoding

A convolutional encoder is just a shift register and a few XOR gates. Each input bit is sent as two coded bits that depend on it and on the six bits before it. Noise flips some of those coded bits. The receiver's job is to find the input sequence most likely to have produced what it heard.

In 1967 Andrew Viterbi published an algorithm that does this exactly, at a cost that grows only linearly with the length of the message. The encoder can be in 2^(K−1) = 64 states. For every received symbol the decoder:

1. **Adds:** for each state, extends the two paths that can reach it, adding the cost of each path's disagreement with the received symbol.
2. **Compares and selects:** keeps the cheaper of the two paths and records which one won (one survivor bit per state).
3. **Traces back:** once enough symbols have arrived, follows the recorded decisions backwards from the best state to recover the input bit from D symbols ago.

**Who uses it, and why.** Viterbi decoding became the standard way to decode convolutional codes because it is optimal and easy to build in hardware. Since the 1970s it has decoded telemetry from deep-space missions, starting with Voyager, through NASA and later the CCSDS standards. The same K=7 171/133 code is in Wi-Fi (802.11a/g), DVB-S satellite television and GPS L5. Variants of the algorithm read bits off disk-drive platters and find the most likely word sequence in speech recognisers. A decoder sits in the receive path of every such link and has to keep up with the symbol rate, so it is usually dedicated hardware.

**Voyager.** Voyager's encoder is the same few gates as above. Its decoder is on the ground, at the Deep Space Network, and works on 3-bit soft decisions. Viterbi decoders leave their few remaining errors in short bursts. Voyager 2's Reed-Solomon outer code, used at Uranus in 1986 and Neptune in 1989, corrects those bursts. CCSDS later standardised that pairing as its concatenated code, which is what this chip's transmitter produces.

## Our approach

The goal was the whole decoder, plus a transmitter, in the smallest Tiny Tapeout footprint without giving up traceback depth.

### Decoder (`src/viterbi_core.v` and below)

- **One add-compare-select unit** sweeps the 64 states, one per clock, instead of 64 units working in parallel. That trades speed (68 clocks per bit) for area.
- **Path metrics are 4 bits.** Each symbol subtracts the previous minimum, so the metrics stay in range indefinitely: stored values are at most 12 by construction, and candidate sums at most 14. The decoded bits are identical to an 8-bit saturating core.
- **Survivor memory holds D−6 rows.** Each stored decision already implies the input bit six symbols earlier, so traceback depth 32 needs only 26 x 64 latch bits. Rows are read through one-hot AND-OR selects.
- **Traceback overlaps the next sweep,** so each bit costs 68 clocks instead of 94.
- **Hard decision.** The pins carry two hard bits per symbol. That costs about 2 dB against Voyager's 3-bit soft decisions, in exchange for pins and area.

### Transmitter (`src/ccsds_tx.v`)

- The Reed-Solomon encoder is bit-serial (Berlekamp dual basis). Its 256-bit parity register is one of the decoder's path-metric banks, so the transmitter and decoder take turns: `ui_in[6]` selects the transmitter and holds the receive path in reset.
- At rate 1/2 the transmitter's output can be fed straight back into the decoder, with G2 un-inverted.
- Punctured rates are for external receivers such as gr-satellites.

### Robustness

- **No hang states.** The control logic is flag-based. Every state, including those reachable only through an upset or a bad power-up, returns to idle.
  - SymbiYosys bounded model checking starts from an arbitrary value in every register. It shows that ready returns within 67 clocks in Mode 0 and 272 in Mode 1, and that with symbols supplied, decoded bits flow every 68 clocks within 4,480 clocks. The harness is not in the repository yet.
  - Fault injection: about 880k upset trials, with no hang.
- **Ready is a register,** so `uo_out[2]` cannot glitch within a clock.
- **A stuck survivor bit is not fatal.** It costs about 0.1% bit error rate.

### Verification

- **cocotb** (`test/`):
  - The decoder is checked against scikit-commpy in both modes, with noise.
  - The transmitter is checked against Reed-Solomon vectors derived from gr-satellites.
  - The transmitter's output is decoded by the decoder (loopback), and upset recovery is tested.
  - The suite runs at K=7, 5 and 3. CI runs it at K=7, both as plain RTL and with the GF180 cell models.
- **CI** hardens the design with the Tiny Tapeout GDS action, then runs the precheck and the gate-level test.
- **FPGA:** the chip RTL passed 17 checks on the PYNQ-Z2 board. They include 27 billion bits decoded at speed, with the bit error rate matching theory, and the transmit-to-receive loopback with Reed-Solomon and randomizer.

## FPGA demo

The same RTL runs on a PYNQ-Z2 (Zynq-7020) behind an AXI frame buffer. The live demo is at **[viterbi.ashvinverma.com](https://viterbi.ashvinverma.com)**: encode a message or an image, add channel noise, and decode it on the board. It shows the trellis and plots the measured bit error rate against theory. The public demo runs an earlier build of the K=7 core.

- `fpga/zynq_zc7020/`: the block design, the AXI bridge, the trellis capture and an on-chip BER tester.
- `fpga/zynq_zc7020/pynq_agent/`: the board agent.
- `fpga/zynq_zc7020/web/`: the web UI.

The FPGA build swaps the ASIC-only cells (clock gate, mux latch) for plain flops and latches, selected by defines, so both targets build from the same source files.

## Scala (Chisel) equivalent

Branch [`chisel-gen`](../../tree/chisel-gen/chisel) has a parameterised Chisel 6 generator for the decoder, with a bit-accurate Scala reference model.

- **Parameters:** K, traceback depth, rate 1/n up to 1/8, hard or soft decision, and plug-in path-metric and survivor storage.
- **Wrappers:** the Tiny Tapeout top, and a Chipyard TileLink peripheral for RISC-V SoCs.
- **Checks:** its output passes the same cocotb suite, and matches the Verilog pin for pin in lockstep simulation.

It tracks an earlier core than the one on this chip (6-bit modulo metrics, no traceback overlap, no transmitter, no hardening). The Verilog here remains the source of truth.

## Repository layout

| Path | Contents |
|---|---|
| `src/` | Chip RTL (Verilog/SystemVerilog). The top module is `tt_um_ashvin_viterbi` in `project.v`; `config.json` holds the LibreLane settings. |
| `test/` | cocotb testbench: `test.py` (decoder, modes, noise, upsets, transmit/receive handover) and `test_ccsds.py` (transmitter and loopback) |
| `docs/info.md` | Datasheet shown on the Tiny Tapeout site |
| `fpga/zynq_zc7020/` | PYNQ-Z2 demo: block design, bridge, board agent, web UI |
| `info.yaml` | Tiny Tapeout project metadata and pinout |

## Running the tests

Requirements: Python 3 with `cocotb>=2`, `scikit-commpy` and `pytest` (see `test/requirements.txt`), plus Icarus Verilog. On Windows, run them under WSL.

```sh
cd test
make                       # K=7 RTL, full suite
make ICG=1                 # as the ASIC builds it: GF180 clock-gate and mux-latch cell models
make ICG=1 SURV=latq       # the same with library latches (SURV=mux|latq|sr)
TB_K=5 make                # the same RTL at K=5 or K=3 (TB_K=3)
make -f Makefile.rate      # rate-1/n core tests (RATE_K, RATE_POLYS, RATE_D)
make GATES=yes PDK=gf180mcuD   # gate level, after copying the hardened netlist to gate_level_netlist.v
```

## About Tiny Tapeout

[Tiny Tapeout](https://tinytapeout.com) is an educational project that makes it easier and cheaper to get digital and analog designs manufactured on a real chip. See the [FAQ](https://tinytapeout.com/faq/) and the [local hardening guide](https://www.tinytapeout.com/guides/local-hardening/).
