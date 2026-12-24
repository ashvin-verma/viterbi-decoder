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

## Power of full13_r6 (scripts/full_power.tcl, 25 C ambient, 250 LFM, no heat sink)

| activity | total W | dynamic W | junction C |
|---|---|---|---|
| Vivado default (12.5 toggles per 100 clocks) | 3.68 | 3.43 | 67.4 |
| registers, DSP and block RAM of u_ber and u_rxu at 37.6 toggles per 100 clocks (RTL, BER lane at 4 dB) | 7.60 | 6.78 | 112.6 |

The second is over the 85 C limit of the part. Per running lane 0.334 W (decoder 0.24 W,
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
| ps7_init.tcl | processing system set-up for JTAG loading, both builds | d1432275c5faf952ce5a81ee41c96e9846361b8ac442e981baa8a0295e3119db |

Rebuild: `powershell -File fpga/hs/scripts/run_full.ps1 -Tag <name> -Lanes 13 -Mult 18.0 -DivB 3 -DivR 3.0 -Floorplan floorplan_full.tcl`
(`-Lanes 12` for the other) at commit f8bdefd or later with the same rtl/. Neither has been
loaded on a board: nothing of them is measured in hardware.
