# Testbench

[cocotb](https://docs.cocotb.org/en/stable/) tests of the chip through its pins, on Icarus Verilog (`pip install -r requirements.txt`).
[Makefile](Makefile) builds either chip: `tt_um_ashvin_viterbi2` (the default, as in `info.yaml`) or, with `TOP=v1`, the first one, which the FPGA builds use.

- [test.py](test.py): the decoder. Both chips; tests of the internals are per chip.
- [test_ccsds.py](test_ccsds.py): the transmitter, and the transmitter into the decoder. Both chips.
- [test_v2.py](test_v2.py): what is new on the second chip: soft input, punctured rates, receive options, self-test, link quality, the shared memory.
- [ip/](ip): the second chip's core against its reference model, without cocotb.

## How to run

RTL:

```sh
make                    # second chip
make TOP=v1             # first chip
make CELLS=gf180        # second chip with its storage out of library cells (or sky130, or latch)
make COCOTB_TEST_FILTER=selftest
```

Gate level (a subset, the tests marked `gl=True`): harden the project, copy `../runs/wokwi/final/pnl/tt_um_ashvin_viterbi2.pnl.v` to `gate_level_netlist.v`, and run

```sh
make GATES=yes PDK=gf180mcuD PDK_ROOT=...     # or PDK=sky130A
```

A failed test shows in `results.xml` as `<failure>`.

## Waveforms

`make WAVES=1 ...` writes `sim_build/<build>/tb.fst`, for GTKWave or Surfer.
