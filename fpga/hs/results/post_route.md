# Post-route results, xc7z020clg400-1, Vivado 2024.2

Every implementation run that finished, in the order it was made. Fmax is
1 / (target period - worst setup slack) at the slow corner; hold was met in all of
them. LUT = slice LUTs, BRAM = RAMB36 + RAMB18, all after routing.

## Out of context (one block behind a clock buffer, no I/O, no processor)

| run | block | target ns | Fmax MHz | LUT | FF | BRAM | DSP | note |
|---|---|---|---|---|---|---|---|---|
| core_a2_p2576 | decoder, ARCH 2 | 2.576 | 364.3 | 1844 | 3403 | 4+0 | 0 | first version; block RAM mode limits it to 340 |
| core_a2_r2 | decoder, ARCH 2 | 2.576 | 365.6 | 1837 | 3488 | 4+0 | 0 | branch metrics fan out over registers, fast block RAM mode |
| core_a0_r2 | decoder, ARCH 0 | 3.4 | 231.1 | 1812 | 2163 | 2+0 | 0 | one stream, compare-select-add in one clock |
| core_a1_r2 | decoder, ARCH 1 | 2.9 | 230.8 | 1812 | 2172 | 2+0 | 0 | synthesis had merged the speculative adders: same as ARCH 0 |
| core_a2_r3pb | decoder, ARCH 2 | 2.576 | 356.5 | 1869 | 3453 | 4+0 | 0 | write stage turned into shift registers |
| core_a1_r3 | decoder, ARCH 1 | 3.0 | 280.5 | 2839 | 2193 | 2+0 | 0 | one stream, speculative adders |
| core_a2_r4 | decoder, ARCH 2 | 2.576 | 376.1 | 1836 | 5598 | 4+0 | 0 | a copy of the candidates per successor (COPY 1) |
| rs_r1 | Reed-Solomon decoder | 5.0 | 210.4 | 1612 | 1616 | 0+3 | 0 | |
| ber1_r1 | BER tester, 1 lane, COPY 1 | 2.576 | 360.1 | 2583 | 6922 | 9+1 | 4 | |
| core_a2_r5pb | decoder, ARCH 2 | 2.576 | 381.2 | 1836 | 5599 | 4+0 | 0 | COPY 1, inside one clock region |
| rx_r1 | receive chain, 2 streams | 2.576 / 5.0 | 300.0 / 207.5 | 5641 | 9578 | 8+6 | 0 | decoder clock / byte clock |
| ber8_r1 | BER tester, 8 lanes | 2.7 | 277.8 | 20654 | 37483 | 56+4 | 32 | no floorplan, DSP to quantiser without a fabric register |
| rx_r2 | receive chain, 2 streams | 2.576 / 5.0 | 336.0 / 205.7 | 5647 | 9621 | 8+6 | 0 | registered FIFO full flag, pipelined node sync; critical: frame sync counters |
| ber12_r2pb | BER tester, 12 lanes | 2.8 | 294.5 | 31015 | 56826 | 84+6 | 48 | three lanes per clock region; critical: reset of the noise generators (350 loads), next -0.31 ns |

## Full builds (rtl/top_hs.v: processing system, clocks, BER lanes, receive chain; everything placed and routed together)

Bus clock 50 MHz. clk_b: BER lanes, clk_r: receive chain. "closes" means setup, hold and
pulse width of every clock.

| run | lanes | clk_b target / Fmax | clk_r target / Fmax | LUT | FF | BRAM tiles | DSP | closes | note |
|---|---|---|---|---|---|---|---|---|---|
| full12_r1 | 12 | 333.3 / 326.6 | 333.3 / 324.9 | 40202 (75.6 %) | 70236 (66.0 %) | 112.5 (80.4 %) | 52 | no, by 0.08 ns | floorplan_full.tcl; critical: FIFO write enable, clock enable, counters |
| full13_r2 | 13 | 333.3 / - | 333.3 / - | 43177 | 74951 | 122 | - | does not place | 120 slices short of 13300: LUTs with carry chains fill the slices |
| full12_r3 | 12 | 333.3 / 307 | 333.3 / - | about 40200 | about 70300 | 112.5 | 52 | no | stopped after routing at -0.257 ns, before the last optimisation pass |
| full13_r4 | 13 | 320.8 / 303.7 (worst of both clocks) | 320.8 / - | 38298 (synth) | 73358 (synth) | 121 (synth) | 56 | no | 5-LUT comparator and one shared Reed-Solomon decoder make 13 lanes fit; -0.176 ns after routing and the second optimisation pass, critical: compare-select-add of the decoders. The run was stopped by an outside halt during the last re-route, so there are no post-route reports; figures are from synthesis and the router log |
| full12_r5 | 12 | 300.0 / 318.4 | 300.0 / 323.9 | 34033 (64.0 %) | 68647 (64.5 %) | 111.5 (79.6 %) | 52 | **yes** | commit f8bdefd, Mult 18 / Div 3, floorplan_full.tcl; 13105 of 13300 slices; WHS 0.011, WPWS 0.417, aclk +7.1 ns; all nets routed; power 3.53 W at Vivado's default activity, junction 65.7 C; critical: lane 0 to lane 5 register (merged across lanes by synthesis), frame sync state |
| full13_r6 | 13 | 300.0 / 307.1 | 300.0 / 314.8 | 36383 (68.4 %) | 73380 (69.0 %) | 121 (86.4 %) | 56 | **yes** | same RTL as full12_r5 (build id ff39e394), Mult 18 / Div 3, floorplan_full.tcl; 13228 of 13300 slices; WHS 0.016, WPWS 0.417, aclk +3.9 ns; all nets routed; power 3.68 W at Vivado's default activity, junction 67.4 C; critical: noise generator table address (clk_b), compare-select-add of the receive decoder (clk_r) |
| dma12_r1 | 12 | 300.0 / 315.1 | 300.0 / 316.1 | 34890 (65.6 %) | 69356 (65.2 %) | 110.5 (78.9 %) | 52 | **yes** | with the receive chain's DMA (rtl/hsv_dma.v, S_AXI_HP0) instead of the register FIFOs; commit cc56f21 (RTL of 759f785), Mult 18 / Div 3, floorplan_full.tcl, block design bd_hp; 13138 of 13300 slices; WHS 0.011, WPWS 0.417, aclk +4.5 ns; all nets routed; power 3.51 W at Vivado's default activity, junction 65.5 C; critical: compare-select-add (clk_b), frame sync shift register (clk_r) |
| dma13_r1 | 13 | 300.0 / 300.8 | 300.0 / 311.0 | 37183 (69.9 %) | 74084 (69.6 %) | 120 (85.7 %) | 56 | **yes**, by 9 ps | same RTL and options as dma12_r1 with 13 lanes; 13294 of 13300 slices; WHS 0.015, WPWS 0.417, aclk +4.0 ns; all nets routed; power 3.67 W at Vivado's default activity, junction 67.3 C; critical: error counter of lane 2 (clk_b), loop memory address (clk_r) |

### Per block inside full12_r5 (post-route, util_hier.rpt; in full13_r6 a lane and the receive unit differ by less than 10 LUTs)

| block | LUT | FF | RAMB36 + RAMB18 | DSP |
|---|---|---|---|---|
| one BER lane (hsv_ber_lane, COPY 0) | 2305 | 4681 | 5 + 0 | 4 |
| of which the decoder (hsv_core, ARCH 2) | 1622 | 3538 | 4 + 0 | 0 |
| of which the noise generator (hsv_gauss) | 397 | 615 | 1 + 0 | 2 |
| 12 lanes with their register block (hsv_ber) | 27938 | 57067 | 84 + 6 | 48 |
| 13 lanes with their register block (hsv_ber, full13_r6) | 30280 | 61797 | 93 + 7 | 52 |
| receive unit (hsv_rx_unit: chain, test channel, FIFOs, loop, rings) | 5136 | 10669 | 21 + 7 | 4 |
| of which the receive chain (ccsds_rx, one shared Reed-Solomon decoder) | 3934 | 8053 | 8 + 4 | 0 |
| AXI-Lite slave, clocks and system registers, processing-system wrapper, top | 959 | 911 | 0 | 0 |

Throughput at 300 MHz: every BER lane decodes one bit per clock (its two interleaved
streams together): 12 lanes 3.6 Gbit/s, 13 lanes 3.9 Gbit/s of decoded bits checked
against the source.
The receive chain takes one channel symbol per clock (the two streams alternate):
150 Mbit/s of decoded bits at rate 1/2, 262 Mbit/s at 7/8, from the loop memory; from the
host FIFOs at most 80 Msymbol/s per stream (bus crossing).

## DMA of the receive chain (dma12_r1)

rtl/hsv_dma.v: an AXI3 master of its own on S_AXI_HP0, 64 bits, on the 50 MHz bus clock,
in place of the receive unit's register FIFOs (80 Msymbol/s per stream through AXI-Lite).
The Xilinx AXI DMA was not used: in simple mode with both directions it is about 1500 LUTs
and 2500 registers before the interconnect for its control port and the stream converters
for two output streams, and slices are what the device runs out of.

| | LUT | FF | block RAM | note |
|---|---|---|---|---|
| hsv_dma | 892 (88 as distributed RAM) | 962 | 1 RAMB36 | of which the FIFO into clk_r 137 LUT, 167 FF, the RAMB36 |
| receive unit without it, against full12_r5 | -146 | -260 | -2 RAMB36 | register FIFOs removed |
| whole design, dma12_r1 against full12_r5 | +857 | +709 | -1 tile | 33 slices more in use (13138 against 13105) |
| whole design, dma13_r1 against full13_r6 | +800 | +704 | -1 tile | 13294 of 13300 slices; closes by 9 ps instead of 77 |

So the DMA fits beside 13 lanes as well, but with nothing to spare: 6 slices free and 9 ps of
slack in the BER lanes' clock. The 12-lane build keeps 0.16 ns.

Bandwidth. The chain takes one 4-bit symbol per clk_r (its two streams alternate; at rate
1/2 that keeps the decoder busy every other clock, at 7/8 seven clocks in eight). Packed
one byte per symbol pair, 16 symbols to a 64-bit word:

| | needed, clk_r = 300 MHz | S_AXI_HP0, 64 bits at 50 MHz (400 MB/s each way) |
|---|---|---|
| symbols in | 300 Msymbol/s = 150 MB/s = 18.75 M words/s | 37.5 % of the read side |
| frames out | at most 2 x 16.4 MB/s decoded at rate 7/8, 2 x 14.6 MB/s as records (223 data bytes per 259 sent, 8 bytes of status per frame) | 7.3 % of the write side |

Together about 180 MB/s of the PYNQ-Z2's DDR3 (16 bits at 525 MHz, 2.1 GB/s peak). The FIFO
into clk_r (511 words, 27 us of symbols at 300 MHz) has room for 30 requests of 16 words in
flight; the port takes 8.

Checked in simulation (sim/test_hs_top.py, run_top.sh; clk_r 350 MHz there, 175 MB/s), with
an AXI3 memory model in place of the port and the DDR (tb_hs_top.v: 8 requests in flight
each way, read latency 12 clocks, random pauses on a quarter of all handshake clocks, checks
of burst type, size, 4 KB boundaries, WLAST and strobes):
- test_rx_dma: two noisy streams, stream 1 inverted and one symbol late, interleaving depth
  2 (records of 57 words, 4 to 5 bursts each), buffers not aligned to 128 bytes: the frames
  in memory are the frames sent (5 of 5 and 4 of 5; the chain needs the first one of stream
  1 to find its symbol alignment), numbered 0.., none flagged; 85984 symbols reached the
  chain in 85984 clocks (no clock without one); 337 reads, 39 writes, up to 8 reads in
  flight, no protocol fault.
- test_rx_dma_buffer_full: buffers of 2 records and a bit stop with the flag set and the
  two records whole; started again into new buffers, all 4 frames.
- test_commands: `hs_board.py decode` through the DMA, 6 of 6 frames on each stream.
- the other four tests of the full top as before (identity and clocks, BER lane against the
  C++ model, loop source against the Python noise model, wrong expectation and slip).

Not checked: the processing system's real port and DDR (latency, the AFI's own limits),
PYNQ's allocator and cache flushes (hs_board.PynqMem), anything on hardware.

## Power of full13_r6 (scripts/full_power.tcl, 25 C ambient, 250 LFM, no heat sink)

| activity | total W | dynamic W | junction C |
|---|---|---|---|
| Vivado default (12.5 toggles per 100 clocks) | 3.68 | 3.43 | 67.4 |
| registers, DSP and block RAM of u_ber and u_rxu at 37.6 toggles per 100 clocks (RTL, BER lane at 4 dB) | 7.60 | 6.78 | 112.6 |

For dma12_r1 the same two estimates give 3.51 W / 65.5 C and 6.97 W / 105.4 C (the DMA
0.03 W of it), for dma13_r1 3.67 W / 67.3 C and 7.67 W / 113.5 C. The second is over the 85 C limit of the part. Per running lane 0.334 W (decoder 0.24 W,
noise generator 0.05 W); lanes held in reset by the LANES register draw little besides
their clock. Without a heat sink about 5 running lanes stay below 85 C on this estimate;
host/hs_board.py runs 4 by default. Vivado warns that the uniform activity also toggles
reset nets, so the estimate is on the high side; it is not measured.

## Delivered bitstream

`D:/viterbi-ci/v2/fpga/deliver` (not in the repository):

| file | run | SHA-256 |
|---|---|---|
| top_hs.bit | full13_r6: 13 lanes, both fast clocks 300 MHz | 2c6c934da924e046ada1661071d8f8d48bb1b65eafea699f8c8edf657b126427 |
| top_hs_12lane.bit | full12_r5: 12 lanes, 300 MHz, more slack (+0.192 ns against +0.077) | 2ba13862f3c9c6d4cb3e2753eb01bd24937da54b66184ecabc1fc972cf671388 |
| top_hs_dma.bit | dma12_r1: 12 lanes, receive chain fed by DMA, 300 MHz | 173d71e0f5e7cb1589cf9e241e02599704ac3aeaed7a40817e4180f1d1f42eba |
| top_hs_dma_13lane.bit | dma13_r1: the same with 13 lanes, 9 ps of slack | 6bbe39c8c8425cf822362fad8fd7931ebabe080c1e7ccc736c40e67c5313ca19 |
| ps7_init.tcl | processing system set-up for JTAG loading, all four builds (the block design with S_AXI_HP0 makes the same file) | d1432275c5faf952ce5a81ee41c96e9846361b8ac442e981baa8a0295e3119db |

Rebuild: `powershell -File fpga/hs/scripts/run_full.ps1 -Tag <name> -Lanes 13 -Mult 18.0 -DivB 3 -DivR 3.0 -Floorplan floorplan_full.tcl`
(`-Lanes 12` for the other) at a commit from f8bdefd to 019d70c (their run_full.ps1 takes the
block design without HP0, D:/viterbi-ci/v2/fpga/bd); top_hs_dma.bit: `-Lanes 12` at commit
759f785 or later (block design D:/viterbi-ci/v2/fpga/bd_hp), `-Lanes 13` for top_hs_dma_13lane.bit. None has been loaded on a board: nothing of
them is measured in hardware.
