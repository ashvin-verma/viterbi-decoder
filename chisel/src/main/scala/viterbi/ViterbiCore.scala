package viterbi

import chisel3._
import chisel3.util._

/** Trellis capture taps (viterbi_core.v dbg_*). */
class ViterbiDebug(p: ViterbiParams) extends Bundle {
  val sweep  = Bool()                    // one ACS result per cycle while high
  val idx    = UInt(p.stateWidth.W)      // destination state of this ACS
  val pm     = UInt(p.pmWidth.W)     // new path metric for idx
  val surv   = Bool()                    // survivor decision (0 = p0, 1 = p1)
  val commit = Bool()                    // end of one trellis step
  val best   = UInt(p.stateWidth.W)      // best (min-metric) state, valid at commit
}

class ViterbiCoreIO(p: ViterbiParams) extends Bundle {
  /** One received symbol per trellis step (rx_sym_valid/ready/rx_sym). */
  val in          = Flipped(Decoupled(UInt(p.symbolWidth.W)))
  /** One decoded bit per accepted symbol once D symbols have been seen. */
  val out         = Valid(Bool())
  /** Start the traceback from state 0 (tail-terminated frames). */
  val forceState0 = Input(Bool())
  val dbg         = if (p.debugTaps) Some(Output(new ViterbiDebug(p))) else None
}

/** tt_um_viterbi_core: one radix-2 ACS per cycle, sweeping destination states
  * j = 0..S-1 for each received symbol, then a D-step traceback. As in the
  * Verilog, the next symbol is not accepted while the traceback is busy.
  *
  * Timing per symbol: IDLE (accept) -> INIT -> S x SWEEP -> COMMIT [-> WRITE]
  * -> IDLE; WRITE exists when the survivor store writes after COMMIT (latch
  * array). Uses whatever reset its parent provides (the TT top gives it the
  * async reset the Verilog uses; storage pointers keep their synchronous
  * resets).
  *
  * Hook-dependent pieces (each matches one of the two RTL versions):
  *  - argmin: AcsArithmetic.orderedArgmin
  *  - first-step metrics: PathMetricStoreImpl.canSeed (seed pulse into the
  *    store) or a read override during the first sweep after reset
  *  - survivor row and write timing: SurvivorStoreImpl.writeAfterCommit
  *  - renormalization: normalize (saturating only)
  */
class ViterbiCore(val p: ViterbiParams) extends Module {
  override def desiredName = s"ViterbiCore_${p.name}"
  require(!p.normalize || p.acs.supportsNormalization, s"normalize=true is not defined for ${p.acs}")

  val io = IO(new ViterbiCoreIO(p))

  private val s   = p.numStates
  private val mw  = p.stateWidth
  private val wm  = p.pmWidth
  private val d   = p.tracebackDepth
  private val writeCycle = p.survivors.writeAfterCommit

  // FSM: plain UInt states so the legacy 4-state machine stays 2 bits wide.
  private val nStates = if (writeCycle) 5 else 4
  private val sIdle   = 0.U
  private val sInit   = 1.U
  private val sSweep  = 2.U
  private val sCommit = 3.U
  private val sWrite  = 4.U
  val state = RegInit(0.U(log2Ceil(nStates).W))

  val pmStore = Module(p.pathMetrics(p))
  val survMem = Module(p.survivors(p))
  val tb      = Module(new Traceback(p))
  val acs     = Module(new AcsUnit(p))

  val tbStart = RegInit(false.B)
  io.in.ready := state === sIdle && !tb.io.busy && !tbStart
  val accept   = io.in.fire

  val sweepIdx = RegInit(0.U(mw.W))
  val lastIdx  = sweepIdx === (s - 1).U
  val inSweep  = state === sSweep
  val inCommit = state === sCommit

  when(state === sIdle) { when(accept) { state := sInit } }
    .elsewhen(state === sInit) { state := sSweep }
    .elsewhen(inSweep) { when(lastIdx) { state := sCommit } }
    .elsewhen(inCommit) { state := (if (writeCycle) sWrite else sIdle) }
    .otherwise { state := sIdle }

  val rxSymQ = RegInit(0.U(p.symbolWidth.W))
  when(accept) { rxSymQ := io.in.bits }

  when(accept) { sweepIdx := 0.U }
    .elsewhen(inSweep && !lastIdx) { sweepIdx := sweepIdx + 1.U }

  // Survivor row for this symbol, one decision per swept state.
  val survRowBits: UInt = if (writeCycle) {
    // Shift register, decision j ends at bit j after S shifts; no reset. It
    // is stable from the last SWEEP edge until the next sweep, bracketing the
    // latch write strobe by at least a cycle on each side.
    val row = Reg(UInt(s.W))
    when(inSweep) { row := (if (s > 1) Cat(acs.io.surv, row(s - 1, 1)) else acs.io.surv) }
    row
  } else {
    val row = RegInit(VecInit(Seq.fill(s)(false.B)))
    when(accept) { row.foreach(_ := false.B) }
      .elsewhen(inSweep) { row(sweepIdx) := acs.io.surv }
    row.asUInt
  }

  // Registered ACS output: the metric write and argmin run one cycle behind
  // the ACS; the last state's write lands on the COMMIT edge.
  val pmQ    = RegNext(acs.io.pm, 0.U)
  val idxQ   = RegNext(sweepIdx, 0.U)
  val pmVldQ = RegNext(inSweep, false.B)

  // Argmin over registered metrics, ties toward the later state. The *_f
  // values include the in-flight candidate (matters during COMMIT).
  val bestState = RegInit(0.U(mw.W))
  val (take, bestMetricF) = if (p.acs.orderedArgmin) {
    val bestMetric = RegInit(p.acs.initOther(p))
    val take       = pmVldQ && !p.acs.better(p, bestMetric, pmQ)
    when(accept) {
      bestMetric := p.acs.initOther(p)
      bestState  := 0.U
    }.elsewhen(take) {
      bestMetric := pmQ
      bestState  := idxQ
    }
    (take, Mux(take, pmQ, bestMetric))
  } else {
    val bestMetric = RegInit(0.U(wm.W))
    val bestVld    = RegInit(false.B)
    val take       = pmVldQ && (!bestVld || !p.acs.better(p, bestMetric, pmQ))
    when(accept) {
      bestVld := false.B
    }.elsewhen(take) {
      bestMetric := pmQ
      bestState  := idxQ
      bestVld    := true.B
    }
    (take, Mux(take, pmQ, bestMetric))
  }
  val bestStateF = Mux(take, idxQ, bestState)

  // Predecessors of destination state j: p0 = j>>1 (input 0), p1 = p0 | MSB.
  val p0 = (sweepIdx >> 1).pad(mw)(mw - 1, 0)
  val p1 = p0 | (1 << (mw - 1)).U(mw.W)
  val inBit = sweepIdx(0)

  // Expected codewords from the generator polynomials: reg = {pred, b}.
  def expected(pred: UInt): UInt = {
    val reg  = Cat(pred, inBit)
    val bits = Array.fill(p.rate)(false.B)
    p.generators.zipWithIndex.foreach { case (g, i) =>
      bits(p.symbolBitOf(i)) = (reg & g.U(p.k.W)).xorR
    }
    VecInit(bits.toSeq).asUInt
  }
  val exp0 = expected(p0)
  val exp1 = expected(p1)

  val bm0 = p.branchMetric(p, rxSymQ, exp0)
  val bm1 = p.branchMetric(p, rxSymQ, exp1)

  // First trellis step: either the store seeds itself on a one-time pulse
  // (legacy pm_bank), or the reads are overridden until the first COMMIT:
  // state 0 reads 0, every other state initOther.
  val (seedPulse, firstSweep) = if (p.pathMetrics.canSeed) {
    val initPending = RegInit(true.B)
    val initPulse   = RegInit(false.B)
    initPulse := false.B
    when(state === sIdle && accept && initPending) {
      initPulse   := true.B
      initPending := false.B
    }
    (initPulse, false.B)
  } else {
    val first = RegInit(true.B)
    when(inCommit) { first := false.B }
    (false.B, first)
  }

  // Renormalization (saturating metrics): if the best metric of the bank
  // about to be read has its MSB set, all of them do; clearing the MSB
  // subtracts 2^(Wm-1).
  val normQ = if (p.normalize) Some(RegInit(false.B)) else None
  normQ.foreach(n => when(inCommit) { n := bestMetricF(wm - 1) })
  def renorm(pm: UInt): UInt = normQ match {
    case Some(n) => Mux(n, Cat(0.U(1.W), pm(wm - 2, 0)), pm)
    case None    => pm
  }

  pmStore.io.init     := seedPulse
  pmStore.io.rdIdx(0) := p0
  pmStore.io.rdIdx(1) := p1
  pmStore.io.rdShift  := inSweep && sweepIdx(0)
  pmStore.io.wrEn     := pmVldQ
  pmStore.io.wrIdx(0) := idxQ
  pmStore.io.wrPm(0)  := pmQ
  pmStore.io.swap     := inCommit

  val initOther = p.acs.initOther(p)
  acs.io.pm0 := (if (p.pathMetrics.canSeed) renorm(pmStore.io.rdPm(0))
                 else Mux(firstSweep, Mux(p0 === 0.U, 0.U(wm.W), initOther), renorm(pmStore.io.rdPm(0))))
  acs.io.pm1 := (if (p.pathMetrics.canSeed) renorm(pmStore.io.rdPm(1))
                 else Mux(firstSweep, initOther, renorm(pmStore.io.rdPm(1))))
  acs.io.bm0 := bm0
  acs.io.bm1 := bm1

  // Survivor write: at COMMIT, or from a flop during the WRITE cycle.
  survMem.io.wrEn    := (if (writeCycle) RegNext(inCommit, false.B) else inCommit)
  survMem.io.row     := survRowBits
  survMem.io.advance := accept
  survMem.io.rdTime  := tb.io.rdTime
  survMem.io.rdState := tb.io.rdState

  // Warm-up: the first traceback starts on the commit that fills row D-1.
  val warmCnt    = RegInit(0.U(p.warmWidth.W))
  val warmedUp   = RegInit(false.B)
  val warmTarget = (d - 1).U(p.warmWidth.W)
  warmCnt := warmCnt + inCommit.asUInt
  when(!warmedUp && inCommit && warmCnt === warmTarget) { warmedUp := true.B }

  // Traceback starts from the best state of the step committing now, at the
  // row that step writes.
  val tbStartTime  = RegInit(0.U(p.timeWidth.W))
  val tbStartState = RegInit(0.U(mw.W))
  tbStart := false.B
  when(inCommit && (warmedUp || warmCnt === warmTarget)) {
    tbStart      := true.B
    tbStartState := Mux(io.forceState0, 0.U, bestStateF)
    tbStartTime  := survMem.io.wrPtr
  }

  tb.io.start       := tbStart
  tb.io.startTime   := tbStartTime
  tb.io.startState  := tbStartState
  tb.io.forceState0 := io.forceState0
  tb.io.survBit     := survMem.io.bit
  io.out            := tb.io.out

  io.dbg.foreach { dbg =>
    dbg.sweep  := inSweep
    dbg.idx    := sweepIdx
    dbg.pm     := acs.io.pm
    dbg.surv   := acs.io.surv
    dbg.commit := inCommit
    dbg.best   := bestStateF
  }
}
