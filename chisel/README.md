# Viterbi decoder: Chisel generator

A parameterised Chisel 6 translation of the Verilog decoder in `../src`. The
Verilog stays the source of truth for the Tiny Tapeout and FPGA builds; this
generator produces the same hardware for the default configuration (checked
pin for pin, see below) and is the starting point for variants and for SoC
integration (Chipyard).

## Layout

```
chisel/
  build.sbt                       Chisel 6.7.0, Scala 2.13.16 (Chipyard 1.15.0 versions)
  src/main/scala/viterbi/
    ViterbiParams.scala           config case class + the TT variants
    ViterbiCore.scala             viterbi_core.v (FSM, sweep, argmin, NORM, warm-up)
    Acs.scala                     AcsArithmetic hook, SaturatingAcs, ModuloAcs (planned), AcsUnit
    BranchMetric.scala            BranchMetricImpl hook, HardHamming, SoftDecision
    Storage.scala                 PathMetricStore / SurvivorStore hooks, flop implementations,
                                  ShiftRegisterPmBank and LatchArraySurvivors (planned)
    Traceback.scala               traceback_v2.v
    TinyTapeoutTop.scala          project.v, sym_unpacker_4x/2x3, bit_packer_8x
    ViterbiStream.scala           FIFO wrapper used by the MMIO peripheral (no rocket-chip deps)
    ReferenceModel.scala          Scala encoder + bit-accurate decoder model
    Emit.scala                    EmitTT / EmitCore
  src/test/scala/viterbi/         ChiselSim (Verilator) tests against ReferenceModel
  equiv/                          lockstep pin comparison against src/project.v (iverilog)
  chipyard/                       TileLink MMIO peripheral + WithViterbi (needs rocket-chip)
../test/Makefile.chisel           runs the unchanged cocotb suite on the emitted Verilog
```

## Configuration

```scala
ViterbiParams(
  k               = 7,                  // constraint length, S = 2^(k-1)
  tracebackDepth  = 32,                 // D
  generatorsOctal = Seq("171", "133"),  // one per coded bit: n entries = rate 1/n, 2 <= n <= 8
  metricWidth     = 8,                  // Wm, checked against the minimum below
  normalize       = true,               // NORM: clear all MSBs once every metric has it set
  acs             = SaturatingAcs,      // AcsArithmetic
  branchMetric    = HardHamming,        // BranchMetricImpl (also fixes the symbol width)
  pathMetrics     = FlopDoubleBank,     // PathMetricStoreImpl
  survivors       = FlopCircularBuffer, // SurvivorStoreImpl
  acsUnits        = 1,                  // ACS units per cycle (only 1 implemented)
  radix           = 2,                  // trellis radix (only 2 implemented)
  debugTaps       = false,              // dbg_* trellis capture outputs
  tag             = None)               // module-name suffix (defaults to a config digest)
```

Encoder convention as everywhere in this repo: `reg = {state, bit_in}`,
`state[0]` newest, `c_i = parity(reg & G_i)`, `sym = (c0 << 1) | c1`.

### Rate 1/n

A symbol is n bits wide. Symbol bit layout for any n: **G0 -> bit 1,
G1 -> bit 0, Gi -> bit i for i >= 2.** That is the existing rate-1/2 and 1/3
layout (`expected_bits.v`) extended, so the Verilog emitted for the existing
configurations is byte-for-byte unchanged. The hard branch metric is the
popcount of `rx ^ expected` over the n bits, `log2Ceil(n+1)` bits wide; the
soft one sums n q-bit distances (`n * (2^q - 1)` at most).

### Metric width

`ViterbiParams` refuses a `metricWidth` below `minMetricWidth`, with
B = largest branch metric (n hard, `n * (2^q - 1)` soft) and M = K-1:

| Arithmetic | Rule | Why |
|---|---|---|
| `SaturatingAcs`, `normalize = true` | `K * B <= 2^(Wm-1)` | live metrics span at most M*B and an ACS adds at most B; renormalization fires only once the best metric reaches 2^(Wm-1), so the largest metric, at most 2^(Wm-1) - 1 + (M+1)*B, must not saturate |
| `SaturatingAcs`, `normalize = false` | `K * B < 2^Wm` | bounded frames only: metrics grow until they saturate |
| `ModuloAcs` (planned) | `2^(Wm-2) > M * B` | the unseeded states start at 2^(Wm-2), which must exceed the spread M*B, and 2^(Wm-2) + M*B must stay below 2^(Wm-1) |

Examples: K=7 rate 1/2 needs Wm >= 5 (saturating) or 6 (modulo); K=7 rate
1/4 needs 6 or 7.

### Extension points

| Hook | Implemented | Planned (stub + TODO in the source) |
|---|---|---|
| `AcsArithmetic` (`add`, `better`, `infinity`) | `SaturatingAcs` (acs_core.v) | `ModuloAcs`: 6-bit wrap-around metrics, no NORM; needs a first-valid argmin and a different seed, so the core refuses it for now |
| `BranchMetricImpl` (symbol width, metric width, metric) | `HardHamming` (ham2/ham3), `SoftDecision(q)` | soft symbols through the TT/MMIO wrappers |
| `PathMetricStoreImpl` (`PathMetricStoreIO`) | `FlopDoubleBank` (pm_bank.v) | `ShiftRegisterPmBank`: shift-register banks exploiting the fixed sweep order |
| `SurvivorStoreImpl` (`SurvivorStoreIO`) | `FlopCircularBuffer` (survivor_mem.v) | `LatchArraySurvivors`: latch rows behind a per-PDK BlackBox |
| `acsUnits`, `radix` | 1, 2 | the store interfaces already carry `acsUnits` lanes; radix-4 notes in `ViterbiParams` |

The TT top (`TinyTapeoutTop`) is verified for rate 1/2 only; rate 1/3
matches `project.v` with `sym_unpacker_2x3`. For 4 <= n <= 6 it elaborates
but is untested: Mode 0 reads the symbol from `ui_in[n:1]` (overlapping
force_state0 and read_ack, as rate 1/3 already does) and Mode 1 unpacks
floor(8/n) symbols per byte (2 for n=4, 1 for n=5 and 6). n = 7 and 8 are
rejected for the TT top. The core and the MMIO peripheral take any n <= 8.

`SoftDecision(q)` is implemented in the core and checked against the
reference model in ChiselSim (noiseless and noisy 3-bit symbols), but neither
the TT pinout nor the MMIO peripheral carries soft symbols yet. The planned
stubs throw at elaboration, which a unit test checks.

## Build, emit, test

The commands below run in WSL. Set `VITERBI_BUILD_DIR` to keep `target/` and
the simulator scratch space out of the source tree.

```sh
cd chisel
sbt test                               # ChiselSim tests (needs verilator)
sbt "runMain viterbi.EmitTT"           # generated/tt: one TT top per variant + the shim
sbt "runMain viterbi.EmitCore"         # generated/core: default ViterbiCore with debug taps

cd ../test
make -f Makefile.chisel SIM=icarus             # K=7 D=32 (default)
TB_K=5 make -f Makefile.chisel SIM=icarus      # K=5 D=24 (23,35)
TB_K=7 TB_D=42 make -f Makefile.chisel SIM=icarus

bash ../chisel/equiv/run_lockstep.sh 300000 1  # pin-by-pin vs src/project.v
```

`EmitTT` and `EmitCore` take an output directory argument; `Makefile.chisel`
reads `GEN_DIR` and `run_lockstep.sh` reads `GEN_DIR` and `LOCKSTEP_BUILD`,
so generated files and simulator output can live outside the source tree.

`EmitTT` writes one `tt_um_ashvin_viterbi_<config>` per entry of
`ViterbiParams.ttVariants` and a small `tt_um_ashvin_viterbi` shim with the
Verilog parameters of `project.v` (K, D_TB, RATE, G0_OCT, G1_OCT, G2_OCT, and
`G_OCT_VEC`: polynomial i at `[32*i +: 32]`, zero selects the G*_OCT values).
The shim picks the matching variant, so `tb.v` and `test.py` run unchanged.

Note: `TB_K=7` in `test/Makefile` builds the RTL with D=42 while `test.py`
assumes D=32 for K=7, so plain `TB_K=7` fails 19 of 29 tests on the Verilog
and on the Chisel output alike. Use the default target (K=7, D=32) or
`TB_K=7 TB_D=42`.

## Chipyard integration

`chipyard/src/main/scala/ViterbiPeripheral.scala` (package `viterbi.chipyard`)
adds a TileLink register-mapped peripheral in the style of Chipyard's GCD
example: `ViterbiTL` (a `ClockSinkDomain` with a `TLRegisterNode`), the
`CanHavePeripheryViterbi` subsystem trait and the `WithViterbi` config fragment.

| Offset | Access | Contents |
|---|---|---|
| 0x00 | r | STATUS: [0] symbol FIFO has space, [1] decoded bit available, [2] idle |
| 0x04 | rw / w | CTRL: [0] force_state0, [1] write 1 = soft reset |
| 0x08 | w | SYM: push a symbol (stalls while the FIFO is full) |
| 0x0C | r | BIT: pop a decoded bit (stalls while empty; poll STATUS[1]) |
| 0x10 | r | COUNT: [15:0] symbols queued, [31:16] bits queued |
| 0x14 | r | INFO: [7:0] K, [15:8] D, [19:16] RATE, [27:20] Wm, [28] NORM |

The first D-1 symbols after a reset produce no bit, so follow a frame with
D-1 zero symbols. The core only takes a symbol while the bit FIFO has room,
so software that pushes symbols without draining bits eventually stalls on a
SYM write: check STATUS[0] before writing, or drain bits as you go.

To add it to a Chipyard 1.15 checkout:

1. Put this directory at `generators/viterbi` (copy, symlink or submodule).
2. In Chipyard's `build.sbt`, add the project and make `chipyard` depend on it
   (`freshProject` keeps sbt from reading `generators/viterbi/build.sbt`):

   ```scala
   lazy val viterbi = freshProject("viterbi", file("generators/viterbi"))
     .dependsOn(rocketchip)
     .settings(libraryDependencies ++= rocketLibDeps.value)
     .settings(Compile / unmanagedSourceDirectories +=
       baseDirectory.value / ".." / "chipyard" / "src" / "main" / "scala")
     .settings(chiselSettings)
     .settings(commonSettings)
   ```
   and add `viterbi` to the `baseProjects` list of `lazy val chipyard`.
3. Mix the trait into `DigitalTop` (`generators/chipyard/src/main/scala/DigitalTop.scala`):

   ```scala
   with viterbi.chipyard.CanHavePeripheryViterbi
   ```
4. Add a config:

   ```scala
   class ViterbiRocketConfig extends Config(
     new viterbi.chipyard.WithViterbi(address = 0x5000,
       core = viterbi.ViterbiParams(k = 7, tracebackDepth = 32)) ++
     new freechips.rocketchip.rocket.WithNHugeCores(1) ++
     new chipyard.config.AbstractConfig)
   ```
   then `make CONFIG=ViterbiRocketConfig` in `sims/verilator`.

Bare-metal use:

```c
#define VIT 0x5000
reg_write32(VIT + 0x04, 2);                       // soft reset
for (int i = 0; i < nsyms; i++) {
  while (!(reg_read32(VIT) & 1))                  // symbol FIFO full:
    while (reg_read32(VIT) & 2)                   //   drain decoded bits
      bits[nbits++] = reg_read32(VIT + 0x0C) & 1;
  reg_write32(VIT + 0x08, syms[i]);
}
while (!(reg_read32(VIT) & 4) || (reg_read32(VIT) & 2))
  if (reg_read32(VIT) & 2) bits[nbits++] = reg_read32(VIT + 0x0C) & 1;
```

### Checking the peripheral without Chipyard

`chipyard/build.sbt` builds rocket-chip, cde, diplomacy and hardfloat from
source at the commits Chipyard 1.15.0 pins (rocket-chip `ece7b9ad`, cde
`2bcaeae2`, diplomacy `fe5e131d`, berkeley-hardfloat `0ecaef09`; unpack them
as `rocket-chip/ cde/ diplomacy/ hardfloat/` under `ROCKETCHIP_SRC`) and
compiles the core and the peripheral against them. `ElaborateViterbiTL`
elaborates `ViterbiTL` behind a `TLFragmenter` with an external TileLink
master port, and `chipyard/tb/run_tl.sh` drives that port in iverilog: it
reads INFO, soft-resets, pushes 337 encoded symbols (with 3 channel errors)
through SYM while polling STATUS, drains BIT and checks every decoded bit.

What this does not cover: `CanHavePeripheryViterbi` and `WithViterbi` compile
against rocket-chip's `BaseSubsystem`, but they have not been elaborated
inside a Chipyard `DigitalTop`, and no RISC-V software has run against the
peripheral.

## Verification status

| Check | Result |
|---|---|
| cocotb `test.py` on emitted Verilog, TB_K=5 (K=5, D=24) | 29/29 pass |
| cocotb, default (K=7, D=32) | 29/29 pass |
| cocotb, TB_K=7 TB_D=42 | 29/29 pass |
| cocotb, TB_K=3 (K=3, D=12) | 29/29 pass |
| cocotb, plain TB_K=7 (RTL D=42, test D=32) | 10/29, same tests and simulated times as `src/` |
| lockstep pins vs `src/project.v`, 4 configs x 300k random cycles | 0 mismatches |
| ChiselSim vs `ReferenceModel` (20 tests: K=3/5/7, rate 1/3, 1/4 (K=7, 171/133/165/117) and 1/5 (K=5, 25/27/33/35/37) with 10% channel errors and no decoded bit errors, rate 1/5 soft, D=21, Wm=5 renorm, NORM off, soft 3-bit, FIFO wrapper, n=2..8 elaboration, width rules) | pass |
| rocket-chip compile + TileLink register-map sim | pass |

Per test, pass/fail and simulated time match the hand-written Verilog in
every cocotb configuration above. Rates other than 1/2 are checked against
the Scala model only; there is no cocotb or Verilog reference for them yet.
