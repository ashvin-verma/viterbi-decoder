package viterbi

import chisel3._
import chisel3.util._

// ---------------------------------------------------------------------------
// Path-metric storage
// ---------------------------------------------------------------------------

/** Interface between the sweep and the path-metric storage.
  *
  * Per trellis step the core reads the metrics of the previous step (two
  * predecessors per ACS unit, combinationally) and writes the new metric of
  * each destination state, one cycle after the read (pm_q pipeline in
  * viterbi_core.v). `swap` marks the end of a step; the write that lands on
  * the same edge still goes to the step being finished.
  *
  * Access order with one radix-2 ACS: destination j = 0..S-1 reads
  * j>>1 and (j>>1)|2^(M-1), writes j. Alternative storage may rely on that
  * order (see ShiftRegisterPmBank).
  */
class PathMetricStoreIO(p: ViterbiParams) extends Bundle {
  /** Seed the bank about to be read: state 0 gets 0, the rest infinity. */
  val init  = Input(Bool())
  val rdIdx = Input(Vec(2 * p.acsUnits, UInt(p.stateWidth.W)))
  val rdPm  = Output(Vec(2 * p.acsUnits, UInt(p.metricWidth.W)))
  val wrEn  = Input(Bool())
  val wrIdx = Input(Vec(p.acsUnits, UInt(p.stateWidth.W)))
  val wrPm  = Input(Vec(p.acsUnits, UInt(p.metricWidth.W)))
  val swap  = Input(Bool())
}

abstract class PathMetricStore(val p: ViterbiParams) extends Module {
  val io = IO(new PathMetricStoreIO(p))
}

/** Factory hook selected by [[ViterbiParams.pathMetrics]]. */
trait PathMetricStoreImpl {
  def apply(p: ViterbiParams): PathMetricStore
  def suffix: String = ""
}

/** pm_bank.v: two flop banks, combinational read from the "previous" bank,
  * writes into the other one, roles swap at the end of each step. Only the
  * bank pointer is reset (synchronously); the banks are seeded by `init`.
  */
case object FlopDoubleBank extends PathMetricStoreImpl {
  def apply(p: ViterbiParams): PathMetricStore = new FlopDoubleBankStore(p)
}

class FlopDoubleBankStore(p: ViterbiParams) extends PathMetricStore(p) {
  override def desiredName = s"PmBank_${p.name}"
  private val s = p.numStates

  val bank0 = Reg(Vec(s, UInt(p.metricWidth.W)))
  val bank1 = Reg(Vec(s, UInt(p.metricWidth.W)))
  // pm_bank.v resets prev_A synchronously even though the core is async.
  val prevA = withReset(reset.asBool) { RegInit(true.B) }
  when(io.swap) { prevA := !prevA }

  for (i <- 0 until 2 * p.acsUnits)
    io.rdPm(i) := Mux(prevA, bank0(io.rdIdx(i)), bank1(io.rdIdx(i)))

  private val seed = VecInit(Seq(0.U(p.metricWidth.W)) ++ Seq.fill(s - 1)(p.acs.infinity(p)))
  when(io.init) {
    when(prevA) { bank0 := seed }.otherwise { bank1 := seed }
  }
  when(io.wrEn) {
    for (u <- 0 until p.acsUnits) {
      when(prevA) { bank1(io.wrIdx(u)) := io.wrPm(u) }.otherwise { bank0(io.wrIdx(u)) := io.wrPm(u) }
    }
  }
}

/** Planned: shift-register path-metric banks (no read/write decoders).
  *
  * With the j = 0..S-1 sweep the reads walk the previous bank as
  * 0,0,1,1,2,2,... (p0) and S/2,S/2,S/2+1,... (p1) while writes arrive in
  * order 0,1,2,...; so the previous bank can be two S/2-entry shift registers
  * (lower and upper half) that advance every second cycle, and the current
  * bank a shift register that shifts in pm_q each cycle. At `swap` the
  * current bank becomes the previous one (re-split into halves), which also
  * removes the bank-pointer mux. `init` loads the seed pattern.
  * TODO(shift-pm): implement; it must keep the one-cycle write latency of
  *   PathMetricStoreIO, and the index ports become assertions only.
  */
case object ShiftRegisterPmBank extends PathMetricStoreImpl {
  def apply(p: ViterbiParams): PathMetricStore =
    throw new NotImplementedError("ShiftRegisterPmBank is a planned variant (see Storage.scala)")
  override def suffix: String = "_srpm"
}

// ---------------------------------------------------------------------------
// Survivor storage
// ---------------------------------------------------------------------------

/** Circular buffer of D survivor rows, one S-bit row per trellis step,
  * written at COMMIT and read one bit at a time by the traceback.
  * `wrPtr` is the row the next write goes to (the row just written when the
  * traceback starts, since the start is registered on the same COMMIT edge).
  */
class SurvivorStoreIO(p: ViterbiParams) extends Bundle {
  val wrEn    = Input(Bool())
  val row     = Input(UInt(p.numStates.W))
  val wrPtr   = Output(UInt(p.timeWidth.W))
  val rdTime  = Input(UInt(p.timeWidth.W))
  val rdState = Input(UInt(p.stateWidth.W))
  val bit     = Output(Bool())
}

abstract class SurvivorStore(val p: ViterbiParams) extends Module {
  val io = IO(new SurvivorStoreIO(p))
}

trait SurvivorStoreImpl {
  def apply(p: ViterbiParams): SurvivorStore
  def suffix: String = ""
}

/** survivor_mem.v: D x S flops, synchronous-reset write pointer, write-first
  * read bypass when the traceback reads the row being written. */
case object FlopCircularBuffer extends SurvivorStoreImpl {
  def apply(p: ViterbiParams): SurvivorStore = new FlopSurvivorMem(p)
}

class FlopSurvivorMem(p: ViterbiParams) extends SurvivorStore(p) {
  override def desiredName = s"SurvivorMem_${p.name}"
  private val d = p.tracebackDepth

  val mem   = Reg(Vec(d, UInt(p.numStates.W)))
  val wrPtr = withReset(reset.asBool) { RegInit(0.U(p.timeWidth.W)) }
  when(io.wrEn) {
    wrPtr       := Mux(wrPtr === (d - 1).U, 0.U, wrPtr + 1.U)
    mem(wrPtr)  := io.row
  }
  io.wrPtr := wrPtr
  // An out-of-range rdTime (D not a power of two) is unspecified here and X in
  // the Verilog; the traceback never produces one.
  val rowRd = Mux(io.wrEn && io.rdTime === wrPtr, io.row, mem(io.rdTime))
  io.bit := rowRd(io.rdState)
}

/** Planned: latch-array survivor memory (one latch row per trellis step,
  * clock-gated write enable per row, as in the area-optimised TT designs).
  * Chisel has no latch primitive, so this would wrap a BlackBox with a
  * per-PDK Verilog body (sky130 dlxtp / gf180 latq cells, or a behavioral
  * `always_latch` for simulation) and a write-row decoder in Chisel.
  * TODO(latch-surv): the row data must be stable while the gated enable is
  *   high: capture surv_row in a flop stage before the write (the COMMIT
  *   write then lands one cycle later, so the traceback start and the read
  *   bypass move by one cycle as well).
  */
case object LatchArraySurvivors extends SurvivorStoreImpl {
  def apply(p: ViterbiParams): SurvivorStore =
    throw new NotImplementedError("LatchArraySurvivors is a planned variant (see Storage.scala)")
  override def suffix: String = "_latch"
}
