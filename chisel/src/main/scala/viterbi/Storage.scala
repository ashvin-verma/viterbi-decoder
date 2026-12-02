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
  * j>>1 and (j>>1)|2^(M-1), writes j. Addressed storage uses the index
  * ports; ShiftRegisterPmBank relies on the order and uses `rdShift` instead.
  */
class PathMetricStoreIO(p: ViterbiParams) extends Bundle {
  /** Seed the bank about to be read: state 0 gets 0, the rest initOther
    * (only used when the implementation sets `canSeed`). */
  val init    = Input(Bool())
  val rdIdx   = Input(Vec(2 * p.acsUnits, UInt(p.stateWidth.W)))
  /** High after each odd destination state: the next predecessor pair. */
  val rdShift = Input(Bool())
  val rdPm    = Output(Vec(2 * p.acsUnits, UInt(p.pmWidth.W)))
  val wrEn    = Input(Bool())
  val wrIdx   = Input(Vec(p.acsUnits, UInt(p.stateWidth.W)))
  val wrPm    = Input(Vec(p.acsUnits, UInt(p.pmWidth.W)))
  val swap    = Input(Bool())
}

abstract class PathMetricStore(val p: ViterbiParams) extends Module {
  val io = IO(new PathMetricStoreIO(p))
}

/** Factory hook selected by [[ViterbiParams.pathMetrics]]. */
trait PathMetricStoreImpl {
  def apply(p: ViterbiParams): PathMetricStore
  /** true: the store seeds itself on `init` before the first sweep.
    * false: the core overrides the reads during the first sweep after reset
    * (state 0 reads 0, every other state initOther). */
  def canSeed: Boolean
  def suffix: String = ""
}

/** pm_bank.v (legacy): two flop banks, combinational read from the
  * "previous" bank, writes into the other one, roles swap at the end of each
  * step. Only the bank pointer is reset (synchronously); `init` seeds a bank.
  */
case object FlopDoubleBank extends PathMetricStoreImpl {
  def apply(p: ViterbiParams): PathMetricStore = new FlopDoubleBankStore(p)
  def canSeed = true
}

class FlopDoubleBankStore(p: ViterbiParams) extends PathMetricStore(p) {
  override def desiredName = s"PmBank_${p.name}"
  private val s = p.numStates

  val bank0 = Reg(Vec(s, UInt(p.pmWidth.W)))
  val bank1 = Reg(Vec(s, UInt(p.pmWidth.W)))
  // pm_bank.v resets prev_A synchronously even though the core is async.
  val prevA = withReset(reset.asBool) { RegInit(true.B) }
  when(io.swap) { prevA := !prevA }

  for (i <- 0 until 2 * p.acsUnits)
    io.rdPm(i) := Mux(prevA, bank0(io.rdIdx(i)), bank1(io.rdIdx(i)))

  private val seed = VecInit(Seq(0.U(p.pmWidth.W)) ++ Seq.fill(s - 1)(p.acs.initOther(p)))
  when(io.init) {
    when(prevA) { bank0 := seed }.otherwise { bank1 := seed }
  }
  when(io.wrEn) {
    for (u <- 0 until p.acsUnits) {
      when(prevA) { bank1(io.wrIdx(u)) := io.wrPm(u) }.otherwise { bank0(io.wrIdx(u)) := io.wrPm(u) }
    }
  }
}

/** pm_shift.v: two S-entry shift-register banks, no address decode.
  *
  * The old bank holds state k at position k and shifts one place toward 0
  * after every odd destination (`rdShift`), so predecessors j>>1 and
  * (j>>1) + S/2 are always at positions 0 and S/2. The new bank shifts each
  * result in at position S-1, so after S writes state k is at position k.
  * The banks swap at COMMIT. Only the bank pointer has a (synchronous) reset;
  * the core overrides the first sweep's reads, so `init` is unused.
  */
case object ShiftRegisterPmBank extends PathMetricStoreImpl {
  def apply(p: ViterbiParams): PathMetricStore = {
    require(p.acsUnits == 1, "ShiftRegisterPmBank assumes one ACS per cycle")
    new ShiftPmStore(p)
  }
  def canSeed = false
  override def suffix: String = "_srpm"
}

class ShiftPmStore(p: ViterbiParams) extends PathMetricStore(p) {
  override def desiredName = s"PmShift_${p.name}"
  private val s = p.numStates

  val oldIsA = withReset(reset.asBool) { RegInit(true.B) }
  when(io.swap) { oldIsA := !oldIsA }

  val bankA = Reg(Vec(s, UInt(p.pmWidth.W)))
  val bankB = Reg(Vec(s, UInt(p.pmWidth.W)))
  val shiftA = Mux(oldIsA, io.rdShift, io.wrEn)
  val shiftB = Mux(oldIsA, io.wrEn, io.rdShift)
  for ((bank, shift) <- Seq((bankA, shiftA), (bankB, shiftB))) {
    when(shift) {
      for (i <- 0 until s - 1) bank(i) := bank(i + 1)
      bank(s - 1) := io.wrPm(0)
    }
  }
  io.rdPm(0) := Mux(oldIsA, bankA(0), bankB(0))
  io.rdPm(1) := Mux(oldIsA, bankA(s / 2), bankB(s / 2))
}

// ---------------------------------------------------------------------------
// Survivor storage
// ---------------------------------------------------------------------------

/** Circular buffer of D survivor rows, one S-bit row per trellis step, read
  * one bit at a time by the traceback. `wrPtr` is the row being written by
  * the step that is committing, which is where the traceback starts.
  */
class SurvivorStoreIO(p: ViterbiParams) extends Bundle {
  /** Write `row` (at COMMIT, or in the WRITE cycle after it; see
    * [[SurvivorStoreImpl.writeAfterCommit]]). */
  val wrEn    = Input(Bool())
  val row     = Input(UInt(p.numStates.W))
  /** A new symbol was accepted. */
  val advance = Input(Bool())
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
  /** true: the core adds a WRITE state after COMMIT, drives `wrEn` from a
    * flop that is high for that one cycle, and keeps `row` stable (shifted
    * in during SWEEP, no reset) from the end of the sweep to the next one.
    * false: `wrEn` is the COMMIT state itself and the row is an addressed,
    * reset register cleared at each accepted symbol. */
  def writeAfterCommit: Boolean
  def suffix: String = ""
}

/** survivor_mem.v (legacy): D x S flops, written at COMMIT; the write
  * pointer advances with the write; write-first read bypass. */
case object FlopCircularBuffer extends SurvivorStoreImpl {
  def apply(p: ViterbiParams): SurvivorStore = new FlopSurvivorMem(p)
  def writeAfterCommit = false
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

/** survivor_latch.v: D rows x S bits of transparent latches.
  *
  * Writes are safe without timing analysis on the latch enables: the write
  * strobe comes straight from a flop (high for the WRITE cycle), the row
  * select is a one-hot ring of flops, so each row enable is one AND of two
  * flop outputs, and the core keeps the row data stable for at least a cycle
  * on either side of the strobe. The ring and the binary pointer advance
  * when the next symbol is accepted, so during COMMIT and WRITE they name the
  * row being written. Chisel has no latches, so the array itself is the
  * [[LatchRows]] BlackBox (inline `always_latch`, as in survivor_latch.v).
  */
case object LatchArraySurvivors extends SurvivorStoreImpl {
  def apply(p: ViterbiParams): SurvivorStore = new LatchSurvivorMem(p)
  def writeAfterCommit = true
  override def suffix: String = "_latch"
}

class LatchSurvivorMem(p: ViterbiParams) extends SurvivorStore(p) {
  override def desiredName = s"SurvivorLatch_${p.name}"
  private val d = p.tracebackDepth

  val wrPtr  = withReset(reset.asBool) { RegInit(0.U(p.timeWidth.W)) }
  val rowSel = withReset(reset.asBool) { RegInit(1.U(d.W)) }   // one-hot copy of wrPtr
  when(io.advance) {
    wrPtr  := Mux(wrPtr === (d - 1).U, 0.U, wrPtr + 1.U)
    rowSel := (if (d > 1) Cat(rowSel(d - 2, 0), rowSel(d - 1)) else rowSel)
  }

  val rows = Module(new LatchRows(p))
  rows.io.wr_strobe := io.wrEn
  rows.io.row_sel   := rowSel
  rows.io.surv_row  := io.row

  io.wrPtr := wrPtr
  // Row r holds bits [r*S +: S]; S is a power of two, so (time, state) is bit
  // {time, state}. Out-of-range times (D not a power of two) never occur.
  io.bit := rows.io.rows(Cat(io.rdTime, io.rdState))
}

/** The latch array of survivor_latch.v: row r is transparent while
  * wr_strobe & row_sel[r]. */
class LatchRows(p: ViterbiParams) extends BlackBox with HasBlackBoxInline {
  private val d = p.tracebackDepth
  private val s = p.numStates
  private val rowsName = s"LatchRows_${p.name}"
  override def desiredName = rowsName
  val io = IO(new Bundle {
    val wr_strobe = Input(Bool())
    val row_sel   = Input(UInt(d.W))
    val surv_row  = Input(UInt(s.W))
    val rows      = Output(UInt((d * s).W))
  })
  setInline(s"$rowsName.sv",
    s"""// Latch array of survivor_latch.v (generated by viterbi.LatchRows).
       |module $rowsName (
       |  input  wire               wr_strobe,
       |  input  wire [${d - 1}:0]  row_sel,
       |  input  wire [${s - 1}:0]  surv_row,
       |  output wire [${d * s - 1}:0] rows
       |);
       |  genvar r;
       |  generate
       |    for (r = 0; r < $d; r = r + 1) begin : g_row
       |      wire en = wr_strobe & row_sel[r];
       |      logic [${s - 1}:0] q;
       |      always_latch begin
       |        if (en) q = surv_row;
       |      end
       |      assign rows[r*$s +: $s] = q;
       |    end
       |  endgenerate
       |endmodule
       |""".stripMargin)
}
