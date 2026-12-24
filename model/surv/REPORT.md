# Survivor memory of the second Viterbi decoder: report

Copy of D:/viterbi-ci/v2/surv/REPORT.md. File names in the text are relative to that directory; results/ here holds ber/, ber2/,
REPORT_c_ber.md, top_area.log (every layout), synth_area.log and the test logs.

## (a) RTL to merge

Branch asic-v2-surv (worktree D:/viterbi-ci/wt-v2-surv, pushed to origin). The RTL is final at 0539a49, which changes only the Sky130
cells of vit_tech.v over f9edb76; later commits add only model/surv/REPORT.md and model/surv/results. It contains asic-v2-inplace at
c56b2a5 (60 ns clock, 4-bit saturating metrics), so merging it back is a fast-forward as long as that has not moved.

New modules
- src/surv_array.v: ROWS x W latch rows, one row written per symbol, one whole row read per clock. FPGA/default build: a memory
  array (distributed RAM).
- src/surv_unit.v: rows, row counter, traceback, warm-up. Parameters ROWS (any number, at most 33 at K = 7 with NDEC = 1),
  NDEC (bits per traceback, for more rows), PACK (0: 64-bit rows; 1: 58; 2: 56, needs the tie rule TIE0).
  Depth D = ROWS + 6 - 2(NDEC - 1). The decoded bit leaves ROWS + 1 clocks after COMMIT, as before.
- They replace src/surv_mem.v (still in the tree, no longer used).

Changes in existing files
- project_v2.v: parameter Q is gone, PMW stays; ROWS = 33 and PACK = 2 are the defaults (D = 39). localparam DEPTH for the test benches.
- viterbi_core_ip.v: parameters ROWS, NDEC, PACK; Q still works (ROWS defaults to Q*(K-1), PACK to 0).
- acs_bfly.v: parameter TIE0, default 0 = unchanged; the core sets it when PACK = 2. test/ip/model.py follows (argument tie0).
- pm_mem.v: DEC = 0 drops the decision bit when PACK != 0; one driver per word select (u_sb).
- vit_tech.v: new cells vit_buf (drive 1 to 4) and vit_and2; vit_word has STRONG (drive-4 outputs) and SEG (piece drivers).
- project_v2.sdc: only `*.u_l/A1` added (data pin of the optional Sky130 mux latch). The names it matches are kept: `u_w.u_en`
  (A1 pulse, A2 select) and `u_l`. Between u_en and the S pins of a survivor row there is now a buffer; the
  -through ... -to constraints cover that path, and sign-off reports latch-enable and latch-data endpoints as before.
- config.json: MAX_FANOUT_CONSTRAINT 32 -> 36 and DESIGN_REPAIR_MAX_CAP_PCT 5. Both are needed for more than 32 rows: at 32
  repair puts all 33 loads of a data bit behind one buf_1 (11 ns edges, measured).
  The Sky130 branch has its own config.json: it needs the same two lines, and its info.yaml the two new file names.
- info.yaml and the test/ip scripts name surv_array.v and surv_unit.v instead of surv_mem.v.

To change outside this branch when merging: branch asic-v2-test (wt-v2-test) assumes Q = 4 and D = 30: test.py V2_Q / D,
test_v2.py calls of ref.decode (now `rows=33, tie0=True`), test_ccsds.py DEC_D = 39, Makefile line 47 (surv_mem.v).

Regression of f9edb76 (v2/regress.sh on an export of the commit, then test/surv; log test/regress_f9edb76.log)

| suite | passed | result |
|---|---|---|
| test/ip/run.sh | 84 of 84 | ALL PASS |
| test/ip/run_top.sh | 11 of 11 | ALL PASS |
| test/ip/run_bist.sh | 3 of 3 | ALL PASS |
| test/ip/run_cells.sh | 11 of 11 | ALL PASS |
| test/ip/run_tx.sh | 4 of 4 | ALL PASS |
| test/ip/run_tx.sh VITERBI_GF180 | 4 of 4 | ALL PASS |
| test/ip/run_tx.sh VITERBI_LATCH | 4 of 4 | ALL PASS |
| test/surv/run.sh cells | 9 of 9 | ALL PASS |
| test/surv/run.sh smoke | 13 of 13 | ALL PASS |

Gate level: the routed 33-row netlist of f9edb76 with the PDK's cell models (functional, unit delay): 5 receive cases (rate codes 0, 3, 4;
noise and random input; with and without gaps) and 2 transmit cases, all pass (test/gl_m7c.log). The same on the tree before the 4-bit
metrics (213b8c9): all pass.

On 0539a49 (Sky130 cells changed): test/ip/run_cells.sh 11 of 11 pass (GF180, Sky130, Sky130 with mux latches; test/cells_0539a49.log),
and verilator lint of all five builds gives no error. The rest of the regression above ran on f9edb76, which has the same flop, latch and GF180 sources.


## (b) Rows and depth for GF180 2x2 under 80 %

**Recommendation: 33 rows of 56 bits (PACK = 2), decision depth D = 39 at every rate.** 77.1 % placed, closes 60 ns (+10.0 ns at the slow corner in this layout). It is
the default of project_v2.v on the branch.
More depth does not fit on this tile. 33 rows is the most that one traceback per symbol can read (34 clocks a symbol). Beyond that NDEC = 2 is
needed, which costs two symbols of depth, so 35 rows would give D = 39 again, and about 35 rows is also where 80 % is reached (estimate: 3.0k um2
a row, 6.5k left).
If the area is wanted for something else: 30 rows (D = 36), one parameter (ROWS), 73.1 % placed.

Measured in full layouts: CI's configuration run locally through detailed routing and sign-off timing; no routing DRC error and no antenna
violation in any of them. On the old sources this local flow gives CI's placed area and buffer count exactly (see the log).

On asic-v2-inplace at c56b2a5 (60 ns, 4-bit metrics):

| build | clock ns | synthesised | placed um2 | utilisation | setup, slow corner | slew violations | repair buffers |
|---|---|---|---|---|---|---|---|
| asic-v2-inplace, 24 rows D=30 (CI run exp-v2-clamp) | 60 | 131,765 | 161,255 | 72.1 % | +3.6 ns | 3,139 | 707 |
| 24 rows, D=30 | 60 | 132,983 | 146,762 | 65.6 % | +3.3 ns | 1,515 | 266 |
| 30 rows, D=36 | 60 | 150,220 | 163,424 | 73.1 % | +8.9 ns | 922 | 235 |
| **33 rows, D=39 (default of the branch)** | 60 | 159,016 | 172,398 | 77.1 % | +10.0 ns | 1,173 | 239 |

Earlier, before the 4-bit metrics (0e0bc5c / 6163585):

| build | clock ns | synthesised | placed um2 | utilisation | setup, slow corner | slew violations | repair buffers |
|---|---|---|---|---|---|---|---|
| asic-v2-inplace, 24 rows D=30 (CI run) | 60 | 135,101 | 166,210 | 74.3 % | +0.4 ns | 3,289 | 822 |
| the same, local run | 70 | 135,101 | 166,210 | 74.3 % | +8.2 ns | 3,278 | 822 |
| 24 rows D=30, m5 | 70 | 136,728 | 150,286 | 67.2 % | +14.0 ns | 1,348 | 258 |
| 30 rows D=36 | 60 | 153,673 | 167,283 | 74.8 % | +3.1 ns | 1,165 | 271 |
| 32 rows D=38, m5 | 60 | 160,675 | 175,107 | 78.3 % | +5.1 ns | 1,911 | 325 |
| 33 rows D=39, m5 | 60 | 163,479 | 178,125 | 79.6 % | +3.5 ns | 1,421 | 320 |
| 33 rows D=39 | 60 | 163,044 | 177,308 | 79.3 % | +2.4 ns | 1,317 | 309 |

m5 = seven enable drivers of drive 2 a row; the others have five of drive 3 (0.4k um2 less at 33 rows).

Why 24 rows shows only +3.3 ns while 30 and 33 rows show +9 and +10 (settled from the paths): the worst path is not in the survivor
memory. It is the metric path, from the base address of the metric memory (g_txmem.u_par.base) through the word selects, the metric read
and the compare-select to the metric register pm1_q: 58.6 ns of the 60. Its cells sit farther apart at 24 rows: ten small repair buffers
on long nets, 10.7 ns together, against 6 (6.9 ns) at 33 rows and 3 (4.1 ns) at 30. A second 24-row layout (placement density 72 % instead
of 70 %, nothing else changed) gives the same picture: 146,714 um2, setup +5.0 ns, same path, again ten buffers and 10.7 ns. The same path
in CI's 24-row build with the old survivor memory has +6.6 ns. Paths in the survivor memory have at least 10.1 ns in the first 24-row
layout (traceback to the decoded bit) and 13.6 ns in the second. So 24 rows closes 60 ns with 3 to 5 ns to spare; the shortfall against 30 and 33 rows is where the placer puts the
metric logic when the survivor array is smaller, which this branch does not change.

Synthesised area per configuration (v2/synth.sh, top level tt_um_ashvin_viterbi2, sources of f9edb76, um2; equal circuits repeat to
about +-1k). Synthesis alone hides the gain: it does not see the repair buffers, 707 before and about 240 now.

| rows | D | GF180 PACK 2 | GF180 PACK 0 | Sky130 PACK 2 | Sky130 PACK 2, mux2_1 latch |
|---|---|---|---|---|---|
| 24 | 30 | 132,983 | 138,914 | 57,140 | 50,759 |
| 26 | 32 | 139,696 | 146,960 | - | - |
| 28 | 34 | 144,694 | 153,203 | - | - |
| 30 | 36 | 150,220 | 159,437 | 64,557 | 56,915 |
| 32 | 38 | 156,628 | 165,665 | - | - |
| 33 | 39 | 159,016 | 169,368 | 69,086 | 60,813 |

Sky130 3x2 at 20 ns (CI's Sky130 configuration run locally the same way, through sign-off timing):

| build | clock ns | synthesised | placed um2 | utilisation | setup, slow corner | slew violations | repair buffers |
|---|---|---|---|---|---|---|---|
| asic-v2-inplace, 24 rows D=30 (CI run exp-v2-sky-clamp) | 20 | 58,577 | 68,297 | 61.6 % | +1.35 ns | 578 | 829 |
| 33 rows, D=39, f9edb76 | 20 | 69,086 | 74,730 | 67.4 % | +2.8 ns | 2,319 | 191 |
| **33 rows, D=39, 0539a49 (Sky130 drivers stronger)** | 20 | 70,922 | 75,674 | 68.3 % | +2.7 ns | 114 | 197 |

On Sky130 the drivers sized for GF180 were too weak for its 0.75 ns edge limit (f9edb76: 1,803 pins behind the buf_2 read-select
pieces, 175 behind the and2_1 write gates). 0539a49 maps drive 3 to buf_4 and makes the gates and2_2 (write) and and2_4 (read):
114 pins left (CI's 24-row build: 578), for 0.9k um2. What is left: three of the packed-data nets into the staging latches (34 pins; each
feeds the same bit of 11 groups), two row write gates
(14 pins, 0.85 ns at most) and logic outside the decoder's memories. Sky130 has its own branch and config.json; the same two config lines
apply there. Unlike GF180, this local Sky130 flow was not compared with CI on old sources at sign-off (only up to global routing).

### What each rate loses at that depth

3-bit input, dB against D = 128 at BER 1e-4 / 1e-5, measured, standard error at most 0.022 dB

| rate | D=30 (today) | D=36 | **D=39** | D=48 | D=64 | D=96 | gain 30 -> 39 |
|---|---|---|---|---|---|---|---|
| 1/2 | 0.11 / 0.07 | 0.03 / 0.01 | 0.02 / 0.00 | 0.01 / 0.00 | 0.00 / 0.00 | 0.00 / 0.00 | 0.10 / 0.06 |
| 2/3 | 0.43 / 0.40 | 0.24 / 0.20 | 0.16 / 0.13 | 0.06 / 0.03 | 0.01 / 0.00 | 0.01 / 0.00 | 0.27 / 0.27 |
| 3/4 | 0.67 / 0.70 | 0.43 / 0.41 | 0.34 / 0.30 | 0.14 / 0.08 | 0.03 / 0.00 | 0.00 / 0.00 | 0.32 / 0.40 |
| 5/6 | 1.08 / 1.13 | 0.82 / 0.85 | 0.68 / 0.67 | 0.45 / 0.39 | 0.16 / 0.09 | 0.01 / 0.00 | 0.40 / 0.46 |
| 7/8 | 1.59 / 1.89 | 1.36 / 1.66 | 1.19 / 1.43 | 0.80 / 0.93 | 0.40 / 0.45 | 0.05 / 0.04 | 0.40 / 0.46 |

Against the proved targets (research/bounds-ber: depth for at most 0.05 dB of loss; upper values, the bounds overstate the loss)

| rate | proved depth, BER 1e-5 / 1e-6 | depth for 0.05 dB in my simulation, 1e-5 | loss at D = 39, 1e-5 |
|---|---|---|---|
| 1/2 | ~33 (simulated) / 33 | 32 | none measurable: target met |
| 2/3 | - / 46 | 44 to 48 | 0.13 dB |
| 3/4 | 64 / 51 | 48 to 56 | 0.30 dB |
| 5/6 | 84 / 70 | 64 to 96 | 0.67 dB |
| 7/8 | 104 / 88 | 64 to 96 (0.04 dB at 96) | 1.43 dB |

The simulation and the bounds do not contradict each other. D = 39 is also exactly the depth at which best-state traceback keeps the full
guaranteed error correction at rate 3/4 (bounds-invariants: 26 / 27 / 39 / 44 / 49 for rates 1/2 to 7/8; not checked by me), so 30 rows,
D = 36, would give that up. Rates 5/6 and 7/8 fall short of it with either.
Rows each rate would need for at most 0.05 dB of loss at 1e-5 (depths from my simulation; rows from D = ROWS + 6 - 2(NDEC - 1), with
ROWS <= 33, 68, 103 for NDEC = 1, 2, 3; area extrapolated from the measured layouts, 2.8k to 3.0k um2 a row, NDEC logic not counted;
the tile's core is 223.7k um2, so 80 % is 178.9k):

| rate | depth | rows (NDEC) | placed um2, estimate | utilisation | fits under 80 % |
|---|---|---|---|---|---|
| 1/2 | 32 | 26 (1) | 152k | 68 % | yes |
| 2/3 | 44 to 48 | 40 to 44 (2) | 193k to 205k | 86 to 92 % | no |
| 3/4 | 48 to 56 | 44 to 52 (2) | 205k to 229k | 92 to 102 % | no |
| 5/6 | 64 to 96 | 60 (2) to 94 (3) | 253k to 355k | over 100 % | no |
| 7/8 | about 96 | 94 (3) | 355k | over 100 % | no |

So only rate 1/2 gets its full depth on this tile; 33 rows (D = 39) is the most any rate can get, and the punctured rates take the losses in
the table above. On an FPGA the rows cost distributed RAM only: the core's ROWS = 90, NDEC = 3 gives D = 92 (simulated against the
reference; not wired through project_v2).

## (c) Slow edges on the decision bits: fixed in the structure

Cause, from the extracted layouts (slow corner, 125 C / 3.0 V): the library keeps an edge under the flow's 3 ns limit only up to about 0.065 pF
per unit of drive. A decision bit had 24 latch inputs (0.11 pF) and on average 0.16 pF of wire on the part before its repair buffer alone,
because its driver, a drive-2 latch, sits in the metric memory and not at its column. Repair works with an estimate of 0.08 fF/um; the routed
wires are several times that, so repair cannot find these nets.

What was changed
1. PACK = 2 collects the row in staging latches that belong to the survivor unit, so the placer puts each at its column (0.08 pF of wire at
   33 rows), and there are 56 columns instead of 64.
2. These staging latches are mux2_4: the same latch circuit as mux2_2 with twice the output stage, +8.8 um2 a bit, 0.44k um2 in all. The six
   row bits that come from flops get a buf_4.
3. A row has one write gate and one read gate, each with local drivers next to its bits (5 x buf_3 and 4 x buf_3). The write pulse has one load
   per row, from a drive-4 output.
4. One driver per digit line and per word select of the metric memory.
5. Sky130 (0539a49): the same structure with buf_4 for drive 3 and and2_2 / and2_4 gates, for its 0.75 ns edge limit. Sky130 3x2 at
   20 ns, 33 rows: 114 pins over the limit against 578 in CI's 24-row build, none on the read selects or the row data columns;
   34 pins remain on three packed-data nets into the staging latches and 14 on two row write gates (see (b)).
Slew repair stays off (DESIGN_REPAIR_MAX_SLEW_PCT 0, as in asic-v2-inplace): nothing here relies on it.

Measured at sign-off, 60 ns, max_ss_125C_3v00

| | asic-v2-inplace, 24 rows (CI) | 30 rows | 33 rows |
|---|---|---|---|
| pins over the 3 ns edge limit, whole chip | 3,139 | 922 | 1,173 |
| of these survivor data pins | 596, worst 7.7 ns | 0 | 0 |
| of these survivor enable pins | 191, worst 5.7 ns | 35, worst 3.2 | 144, worst 3.2 |
| repair buffers | 707, 18.4k um2 | 235, 4.4k | 239, 4.5k |
| setup, worst path | +3.6 ns: write pulse to a survivor row | +9.0: flop to flop | +10.0: write pulse to a metric word |
| routed wire | 390 mm | 291 | 323 |

What is left at 33 rows (1,173 pins on 266 nets): outputs of the AND-OR read trees (aoi222_1, 160 pins), the row enables just over the limit
(157 pins, at most 3.21 ns), and logic outside this block; the worst edge is the receive reset rx_hold behind a buf_1 (10.9 ns).
56 data columns exceed the PDK's 0.2 pF house limit on net capacitance (at most 0.27 pF; the drive-4 output is rated 1.44 pF). These are
warnings in the flow, as before (81 now, 203 in CI's 24-row build).

Tried and dropped (measured on the tree before the 4-bit metrics)
- Rows in pieces without the drive-4 latches: columns at 3 to 4.3 ns, 3,713 pins in all.
- Two drivers per data bit, half the rows each: columns clean, but 56 more buf_3 and no gain once the fanout limit is above the row count.
- A gate per piece of a row instead of one per row: many more loads on pulse and digits, 486 repair buffers instead of 320.
- The fanout limit left at 32 with 33 rows: repair puts all 33 loads behind one buf_1, edges of 11 ns, 5,445 pins.

## (d) BER for all five rates against depth; what is not verified

Full tables with every input format: REPORT_c_ber.md in this directory (its title says (c): the numbering of an older brief).
The table below pools that campaign (ber/) with a second run on other noise that adds the depths 30 to 39, 44 and 56 (ber2/).
Where the two overlap they agree within 0.02 dB.
Model: AWGN, BPSK, best-state traceback, CCSDS puncturing, punctured bits as erasures.

Eb/N0 in dB for the 3-bit input (sign + magnitude 0..3); in brackets the loss against D=128.

| rate | BER | hard, D=32 (first chip) | D=24 | D=28 | D=30 | D=32 | D=34 | D=36 | D=38 | D=39 | D=40 | D=44 | D=48 | D=56 | D=64 | D=96 | D=128 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 1/2 | 1e-04 | 5.71 | 3.99 (0.34) | 3.83 (0.18) | 3.76 (0.11) | 3.73 (0.09) | 3.70 (0.05) | 3.68 (0.03) | 3.67 (0.02) | 3.66 (0.02) | 3.66 (0.02) | 3.65 (0.00) | 3.65 (0.01) | 3.64 (0.00) | 3.65 (0.00) | 3.65 (0.00) | 3.65 (0.00) |
| 1/2 | 1e-05 | 6.47 | 4.66 (0.28) | 4.49 (0.12) | 4.44 (0.07) | 4.42 (0.04) | 4.39 (0.02) | 4.39 (0.01) | 4.38 (0.01) | 4.38 (0.00) | 4.38 (0.01) | 4.37 (0.00) | 4.37 (0.00) | 4.37 (0.00) | 4.37 (0.00) | 4.37 (0.00) | 4.37 (0.00) |
| 2/3 | 1e-04 | 6.30 | 4.87 (0.73) | 4.65 (0.51) | 4.58 (0.43) | 4.50 (0.36) | 4.44 (0.29) | 4.38 (0.24) | 4.33 (0.19) | 4.31 (0.16) | 4.30 (0.15) | 4.23 (0.09) | 4.21 (0.06) | 4.16 (0.01) | 4.16 (0.01) | 4.15 (0.01) | 4.14 (0.00) |
| 2/3 | 1e-05 | 7.05 | 5.60 (0.77) | 5.32 (0.49) | 5.23 (0.40) | 5.14 (0.31) | 5.08 (0.25) | 5.02 (0.20) | 4.98 (0.15) | 4.96 (0.13) | 4.93 (0.11) | 4.89 (0.06) | 4.85 (0.03) | 4.84 (0.01) | 4.83 (0.00) | 4.82 (0.00) | 4.83 (0.00) |
| 3/4 | 1e-04 | 7.12 | 5.62 (0.98) | 5.41 (0.77) | 5.31 (0.67) | 5.23 (0.59) | 5.15 (0.51) | 5.08 (0.43) | 5.02 (0.38) | 4.99 (0.34) | 4.96 (0.32) | 4.87 (0.23) | 4.78 (0.14) | 4.71 (0.07) | 4.67 (0.03) | 4.64 (0.00) | 4.64 (0.00) |
| 3/4 | 1e-05 | 8.00 | 6.41 (1.06) | 6.20 (0.85) | 6.05 (0.70) | 5.95 (0.60) | 5.87 (0.52) | 5.76 (0.41) | 5.69 (0.34) | 5.65 (0.30) | 5.62 (0.27) | 5.53 (0.18) | 5.43 (0.08) | 5.38 (0.03) | 5.36 (0.00) | 5.35 (0.00) | 5.35 (0.00) |
| 5/6 | 1e-04 | 7.97 | 6.74 (1.55) | 6.43 (1.24) | 6.28 (1.08) | 6.23 (1.04) | 6.11 (0.92) | 6.01 (0.82) | 5.93 (0.74) | 5.88 (0.68) | 5.84 (0.65) | 5.74 (0.54) | 5.64 (0.45) | 5.48 (0.28) | 5.35 (0.16) | 5.20 (0.01) | 5.19 (0.00) |
| 5/6 | 1e-05 | 8.73 | 7.77 (1.82) | 7.37 (1.42) | 7.08 (1.13) | 7.05 (1.10) | 6.91 (0.96) | 6.80 (0.85) | 6.69 (0.74) | 6.62 (0.67) | 6.58 (0.64) | 6.45 (0.51) | 6.34 (0.39) | 6.16 (0.21) | 6.03 (0.09) | 5.95 (0.00) | 5.95 (0.00) |
| 7/8 | 1e-04 | 9.56 | 7.41 (1.81) | 7.29 (1.69) | 7.19 (1.59) | 7.11 (1.50) | 7.05 (1.44) | 6.97 (1.36) | 6.82 (1.22) | 6.79 (1.19) | 6.78 (1.18) | 6.65 (1.05) | 6.41 (0.80) | 6.18 (0.57) | 6.00 (0.40) | 5.65 (0.05) | 5.60 (0.00) |
| 7/8 | 1e-05 | 10.63 | 8.39 (2.10) | 8.30 (2.01) | 8.18 (1.89) | 8.10 (1.81) | 8.05 (1.75) | 7.96 (1.66) | 7.75 (1.45) | 7.73 (1.43) | 7.72 (1.43) | 7.61 (1.31) | 7.22 (0.93) | 6.93 (0.64) | 6.75 (0.45) | 6.33 (0.04) | 6.29 (0.00) |

Largest standard error of an entry: 0.022 dB.

### Start-up value C of the states other than 0 (rate 1/2, 3-bit input, whole-frame traceback, 3 to 12 million frames of 176 bits)

Error rate of information bits 0-7 after reset, and the largest metric ever stored:

| Eb/N0 | C=0 | C=3 | C=6 | C=9 | C=12 | C=15 | C=16 | C=18 | C=22 | C=inf |
|---|---|---|---|---|---|---|---|---|---|---|
| 2 dB | 4.09e-02 | 9.37e-03 | 3.60e-03 | 3.29e-03 | 3.29e-03 | 3.29e-03 | 3.29e-03 | 3.29e-03 | 3.29e-03 | 3.29e-03 |
| 3 dB | 9.28e-03 | 1.12e-03 | 3.49e-04 | 3.25e-04 | 3.24e-04 | 3.24e-04 | 3.24e-04 | 3.24e-04 | 3.24e-04 | 3.24e-04 |
| 4 dB | 1.55e-03 | 8.52e-05 | 2.07e-05 | 1.96e-05 | 1.96e-05 | 1.96e-05 | 1.96e-05 | 1.96e-05 | 1.96e-05 | 1.96e-05 |
| max stored | 23 | 23 | 23 | 23 | 24 | 24 | 25 | 27 | 31 | - |

C = 16 (INIT of the core) loses nothing measurable against infinity: the error counts from C = 12 up are equal.

### Checked besides
- Tie rules: the BER model lets one predecessor win every tie; the RTL's rules (PACK = 0 and the TIE0 rule of PACK = 2) on the same noise,
  rates 1/2 and 7/8, D = 30, 39 and 128, 4e7 bits: error counts within 6 %, standard error 4 % (ber2/tie.txt).
- PACK = 2 loses nothing: it stores the same decisions, and the RTL equals the reference bit for bit in every test above.

### Not verified
1. No CI run and no physical checks of the new layouts: my runs stop after sign-off timing. Magic DRC, LVS and the XOR are not run, and
   the local LibreLane is 3.0.0.dev52 against 3.0.14 in CI (on the old sources both give the same placement and buffers).
2. One placement seed per configuration. The data columns sit near the 3 ns edge limit at 33 rows: none over it in three layouts, three
   columns at 3.15 ns in a fourth (the tree before the 4-bit metrics).
   Setup slack differs by several ns from layout to layout (+3.3, +9.0 and +10.0 ns for 24, 30 and 33 rows): the limiting path is the
   metric path, whose cells land differently each time (see (b)). Read it as "closes 60 ns", not as a gain of 6 ns.
3. The timer cannot see that a mux latch has settled before its enable falls. The constraints check that data and enable arrive within the
   half cycle (margins at 60 ns, 33 rows: 14.2 ns data, 10.0 ns enable); the latch's own delay, 2 to 3 ns with its load, comes out of that
   by argument. No SPICE run. mux2_4 as a latch (50 of them) has the schematic of mux2_2 with the output stage doubled, but unlike mux2_2 it
   has not been on a chip.
4. The BER figures come from the C++ model, not from the RTL. The RTL is checked bit for bit against the Python reference on 400 to 3,000
   symbols per case; the C++ model and the Python reference were not compared with each other
   bit by bit.
5. BER assumes the best quantiser step for each rate and a perfectly known puncture phase; one fixed step for all rates was not measured.
6. The BER figures are for full-range metrics. The 4-bit saturation was not simulated here; its own study found no differing bit.
7. The cocotb suite of asic-v2-test was not run on this branch (it needs the changes listed under (a)).
8. Sky130: mux2_1 as a latch (VITERBI_SKY130_MUXLATCH) is unproven in silicon and off by default. The Sky130 layouts are local runs of
   CI's configuration that were not calibrated against CI at sign-off, and its branch (config.json, info.yaml) was not changed.

## Log
- 10:32 Took over at 2b808c9. Pending RTL (rows in pieces) and BER script changes reviewed and committed.
- 10:32 Start-up study complete (ber/start.txt).
- 10:55 Full 2x2 GF180 flow runs locally from CI's merged config (top/top.sh, LibreLane 3.0.0.dev52; CI used 3.0.14),
  through detailed routing, extraction and sign-off timing. Calibration on the 0e0bc5c sources (24 rows, surv_mem):
  local 166,210 um2 placed, 74.3 %, 822 repair buffers, 3,278 slew violations, setup +8.24 ns;
  CI    166,210 um2 placed, 74.3 %, 822 repair buffers, 3,258 slew violations, setup +6.83 ns.
- Slew violations of that build by driver (top/slewnets.py, max_ss_125C_3v00): 858 of 3,258 pins on the 64 decision bits,
  279 on row write enables, about 900 on the state-select nets of the state-first read.
- 11:01 BER depths 30..56 added (ber2), start-up study written up.
- 11:40 (approx.) Layout variants at top level, all through sign-off timing (top/top_area.log). m1 = rows in pieces, drive-2 staging
  latches: 24 rows 155.9k um2, 69.7 %, but 3,713 slew violations (columns at 3 to 4.3 ns instead of 8.2). m3 = drive-4 staging
  latches (mux2_4), drive-2 gates, columns split: 33 rows 180.9k, 80.9 %, setup +10.2; no violation left on data bits, 1,560 on read
  selects. m4 = one gate per row + piece drivers, columns whole, fanout limit still 32: flow puts 33 loads behind a buf_1, 5,445
  violations. m5 = m4 + fanout limit 36, digit drivers, read select drive 3: 33 rows 178.1k, 79.6 %, setup +13.6, 1,398 violations.
- 11:26 asic-v2-inplace moved to 6163585 (60 ns clock, datasheet); merged (505334f). Its worktree also holds uncommitted work on
  4-bit saturating metrics in acs_bfly.v, project_v2.v, viterbi_core_ip.v and test/ip/model.py: not merged, see (a).
- 11:34 Routed and timed at 70 ns with the same RTL (m5): 24 rows 150.3k um2 67.2 %, 30 rows 167.9k 75.1 %, 33 rows 178.1k 79.6 %.
- 11:42 m6 (five enable drivers of drive 3 a row) at 60 ns: 33 rows 177.3k um2, 79.3 %, setup +2.44 ns, 1,317 slew violations.
  Committed as 213b8c9. Full regression started on an export of that commit (test/final_213b8c9.log).
- 12:05 Routed netlist of the final 33-row layout simulated with the PDK's cell models (functional, unit delay): 5 receive cases (rate
  codes 0, 3, 4; noise and random input; with gaps) and 2 transmit cases pass (test/gltop.log, test/gltx.sh).
- 12:08 exp-v2-clamp merged on a side branch, asic-v2-surv-clamp (f9edb76).
- 12:19 asic-v2-inplace is now c56b2a5 (4-bit saturating metrics). It was already merged on the side branch; asic-v2-surv fast-forwarded to
  f9edb76, side branch deleted. Regression (v2/regress.sh), layouts and synthesis table restarted from that commit (sources top/m7c).
  Baseline for comparison is now CI run exp-v2-clamp: 24 rows, 161,255 um2, 72.1 %, setup +3.59 ns at 60 ns, 3,139 slew violations.
- 12-24 03:25 Resumed after the stop. The f9edb76 regression had been cut off in run.sh and WSL restarted: started again from the beginning.
- Sky130 3x2 at 20 ns, 33 rows, through sign-off (f9edb76): 74,730 um2, 67.4 %, setup +2.83 ns, but 2,319 pins over the 0.75 ns
  edge limit (CI's 24-row build: 578), 1,803 of them behind the buf_2 read-select pieces, 175 behind the and2_1 row write gates.
  Sky130 cells strengthened (drive 3 = buf_4, u_en and2_2, read gate and2_4): 0539a49; run_cells 11 of 11 pass, lint clean; layout running.
- 24-row setup question settled from the paths (see (b)): the metric path, placement, not the survivor memory.
- Branch pushed to origin asic-v2-surv on the coordinator's instruction; from here commits carry the Claude Opus 5.5 lines.
- Sky130 3x2 of 0539a49 at 20 ns through sign-off: 75,674 um2, 68.3 %, setup +2.68 ns, 114 pins over the edge limit, DRC 0, antenna 0.
- Second 24-row GF180 layout (density 72 %): 146,714 um2, 65.6 %, setup +5.04 ns, same metric path as the first, ten repair buffers.
- Regression of f9edb76 complete for test/ip: run.sh 84, run_top 11, run_bist 3, run_cells 11, run_tx 4 + 4 + 4, all pass;
  test/surv cells 9 and smoke 13 pass. Nothing of mine is running now.
