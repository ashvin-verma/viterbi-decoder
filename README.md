![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# Viterbi decoder + CCSDS transmitter for Tiny Tapeout (GF180)

A K=7 Viterbi decoder and a CCSDS telemetry transmitter on one 2x2 Tiny Tapeout tile, built for the GF180MCU shuttle.

- **Decoder:** the classic rate-1/2 code with generators 171/133 (octal), used by CCSDS, Voyager and many radios.
- **Transmitter:** sync marker, randomizer, Reed-Solomon (255,223) and the same convolutional code, with optional puncturing.

Pinout, handshakes and test procedure are in the datasheet: **[docs/info.md](docs/info.md)**.

## At a glance

| | |
|---|---|
| Process / tile | GF180MCU (gf180mcuD, 3.3 V), 2x2 tiles |
| Clock | 14.3 MHz (70 ns); setup slack +16 ns in the slow corner |
| Decoder | K=7, 64 states, hard decision, traceback depth 32 |
| Throughput | 68 clocks per decoded bit, about 210 kbit/s |
| Interfaces | Mode 0: one symbol per handshake. Mode 1: byte batch, 4 symbols in and 8 bits out per byte |
| Transmitter | ASM 0x1ACFFC1D, randomizer, RS(255,223) (E=16, I=1, dual basis), conv. code at rate 1/2, 2/3, 3/4, 5/6 or 7/8 |
| Area | 176.8k um² of standard cells, 79% utilization |

## How it works

### Decoder

The decoder is in `src/viterbi_core.v` and the modules below it.

- **ACS:** one add-compare-select unit sweeps the 64 states, one state per clock.
- **Path metrics:** two banks of 4-bit metrics, clock-gated with the GF180 ICG cell. Each symbol subtracts the previous minimum, so the metrics stay in range indefinitely.
  - 4 bits are enough. Stored values are at most 12 by construction, and candidate sums at most 14, so nothing wraps. In simulation the decoded bits are identical to the older 8-bit saturating core.
- **Survivor memory:** 26 x 64 latch bits. Only D−6 rows are needed, because each stored decision already implies the input bit six symbols earlier.
  - Each bit is a `mux2_2` with its output fed back.
  - Rows are read through one-hot AND-OR selects.
- **Traceback:** a 26-step traceback runs during the next symbol's sweep, so each bit costs 68 clocks instead of 94.

### Transmitter

The transmitter is in `src/ccsds_tx.v`.

- **Reed-Solomon:** the encoder is bit-serial (Berlekamp dual basis). Its 256-bit parity register is one of the decoder's path-metric banks.
- **Shared hardware:** because of that shared bank, the transmitter and decoder take turns. `ui_in[6]` selects the transmitter and holds the receive path in reset. The receive path restarts cleanly when `ui_in[6]` is released.
- **Loopback:** at rate 1/2 the transmitter output can be fed straight back into the decoder, with G2 un-inverted. The decoder implements the same CCSDS 171/133 code; `project.v` writes it `'o117`/`'o155` because it counts taps from the newest input.
- **Punctured rates** are for external receivers such as gr-satellites.

## Repository layout

| Path | Contents |
|---|---|
| `src/` | Chip RTL (Verilog/SystemVerilog). The top module is `tt_um_ashvin_viterbi` in `project.v`. `config.json` holds the LibreLane settings. |
| `test/` | cocotb testbench. `test.py` covers the decoder against scikit-commpy, both modes, noise, and the transmit/receive handover. `test_ccsds.py` checks the transmitter against gr-satellites-derived RS vectors, and decodes its output with the decoder (loopback). |
| `docs/info.md` | Datasheet shown on the Tiny Tapeout site |
| `fpga/zynq_zc7020/` | PYNQ-Z2 (Zynq-7020) demo: PS7 + AXI frame buffer, trellis capture, on-chip BER tester, board agent and web UI |
| `info.yaml` | Tiny Tapeout project metadata and pinout |

## Running the tests

Requirements: Python 3 with `cocotb>=2`, `scikit-commpy` and `pytest` (see `test/requirements.txt`), plus Icarus Verilog. On Windows, run under WSL.

```sh
cd test
make                       # K=7 RTL, full suite
make ICG=1                 # as the ASIC builds it: GF180 clock-gate and mux-latch cell models
make ICG=1 SURV=latq       # the same with library latches (SURV=mux|latq|sr)
TB_K=5 make                # the same RTL at K=5 or K=3 (TB_K=3)
make -f Makefile.rate      # rate-1/n core tests (RATE_K, RATE_POLYS, RATE_D)
make GATES=yes PDK=gf180mcuD   # gate level, after copying the hardened netlist to gate_level_netlist.v
```

CI (`.github/workflows`) hardens the design with the Tiny Tapeout GDS action and runs the precheck and the gate-level test. It also runs the RTL suite both plain and with `ICG=1`.

## FPGA demo

The same RTL runs on a PYNQ-Z2 behind an AXI frame buffer. A board agent (`fpga/zynq_zc7020/pynq_agent/`) and a web UI (`fpga/zynq_zc7020/web/`) decode messages and images, show the trellis, and measure the bit error rate against theory. The FPGA build uses plain latches and flops in place of the ASIC-only cells, selected by defines, so the same source files serve both targets.

## Tiny Tapeout

[Tiny Tapeout](https://tinytapeout.com) is an educational project that makes it easier and cheaper to get digital and analog designs manufactured on a real chip. See the [FAQ](https://tinytapeout.com/faq/) and the [local hardening guide](https://www.tinytapeout.com/guides/local-hardening/).
