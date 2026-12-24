# Loading the full build on the PYNQ-Z2

`top_hs.bit` (with `ps7_init.tcl`, run full13_r6: 13 BER lanes and the receive chain at 300 MHz;
`top_hs_12lane.bit` is the 12-lane build, with more timing slack, to try if the 13-lane one
misbehaves) is not in the repository; it is in
`D:/viterbi-ci/v2/fpga/deliver`, SHA-256 in `results/post_route.md`. **It has never
been loaded on a board.** Everything below replaces what is in the FPGA: while
this build is loaded, the public web demo has no decoder. With way 1 the demo
gets "board is reserved" answers meanwhile and comes back by itself.

The FPGA draws far more power with this build than with the demo (estimate in
`results/post_route.md`): with all 13 lanes running at the activity measured in
simulation, Vivado estimates 7.6 W and a junction temperature of 113 C at 25 C
ambient, no heat sink and 250 LFM of air flow; the part is rated for 85 C. Each
running lane adds about 0.33 W, so without a heat sink keep to about 5 lanes
(`ber` runs 4 unless given `--lanes`; a lane that is off is held in reset). Use
the 12 V supply, not USB power, and look at the chip's temperature during the
first long run (`xadcps` under `/sys/bus/iio/devices/iio:device0`,
`in_temp0_raw` etc.); stop at 80 C. Run all lanes only with a heat sink and a fan.

## 1. From the PC, through the board's agent (nothing on the board is restarted)

1. Copy the bitstream next to the demo's, under the name the agent looks for:

       scp D:/viterbi-ci/v2/fpga/deliver/top_hs.bit xilinx@<board>:/home/xilinx/viterbi_agent/viterbi_ps7_k7hs.bit

2. Check that it answers and that both clocks run (each command takes the
   agent's lease, loads this build, and loads the demo's bitstream again at the end):

       cd fpga/hs/host
       python hs_board.py --agent http://<board>:8800 info

   Expected: `mmcm_locked 1`, `clocks_on 1`, `lock_losses 0`, and both measured
   frequencies equal to the nominal ones within 0.1 %.

3. Measure:

       python hs_board.py --agent http://<board>:8800 ber --rate 1/2 --ebn0 3,4,5 --seconds 10 --lanes 4
       python hs_board.py --agent http://<board>:8800 fer --rate 1/2 --ebn0 2.0,2.2,2.4 --depth 5 --seconds 30
       python hs_board.py --agent http://<board>:8800 decode --rate 3/4 --ebn0 5 --frames 20

   `ber` should give the curve in `results/ber_hw.tsv` (15 levels: 4.1e-4 at 3 dB,
   2.1e-5 at 4 dB, 7.0e-7 at 5 dB) and a channel error rate equal to theory in
   three digits. If the channel is right and the decoder is not, or lanes differ
   from each other by more than their statistics, a clock is too fast for the
   part's conditions: that is what this check is for.

If the agent on the board has no `/regs` or no lease (older than commit
776418d), it cannot do this; use way 2.

## 2. On the board itself

    scp top_hs.bit fpga/hs/host/hs_board.py fpga/hs/host/hs_ccsds.py fpga/zynq_zc7020/validate/ccsds_ref.py xilinx@<board>:hs/
    # then on the board, as root in the PYNQ environment, with the web demo's agent stopped
    python3 -c "from pynq import Bitstream; from pynq.ps import Clocks; Bitstream('/home/xilinx/hs/top_hs.bit').download(); Clocks.fclk0_mhz = 50"
    python3 hs/hs_board.py --local info

FCLK0 must be 50 MHz (PYNQ boots with 100): the MMCM multiplies it.

## 3. JTAG, without Linux

As for the demo (`fpga/zynq_zc7020/_program_ps7.tcl`): `fpga -file top_hs.bit`, then
`source ps7_init.tcl; ps7_init; ps7_post_config` in xsdb; registers with `mrd`/`mwr`
from 0x43C00000 (0x43C00000 reads 0x48535631).

## Building it again

    powershell -File fpga/hs/scripts/run_full.ps1 -Tag <name> <options of the run, see results/post_route.md>
