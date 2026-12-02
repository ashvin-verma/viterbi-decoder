package viterbi

import chisel3._
import chisel3.util._

/** Trellis capture taps (viterbi_core.v dbg_*). */
class ViterbiDebug(p: ViterbiParams) extends Bundle {
  val sweep  = Bool()                    // one ACS result per cycle while high
  val idx    = UInt(p.stateWidth.W)      // destination state of this ACS
  val pm     = UInt(p.metricWidth.W)     // new path metric for idx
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
  * Timing per symbol: IDLE (accept) -> INIT -> S x SWEEP -> COMMIT -> IDLE.
  * Uses whatever reset its parent provides (the TT top gives it the async
  * reset the Verilog uses; storage pointers keep their synchronous resets).
  */
class ViterbiCore(val p: ViterbiParams) extends Module {
  override def desiredName = s"ViterbiCore_${p.name}"
  require(p.acs.supportsArgmin, s"${p.acs} needs the argmin changes listed in its TODO")
  require(!p.normalize || p.acs.supportsNormalization, s"normalize=true is not defined for ${p.acs}")

  val io = IO(new ViterbiCoreIO(p))

  private val s   = p.numStates
  private val mw  = p.stateWidth
  private val wm  = p.metricWidth
  private val d   = p.tracebackDepth

  object St extends ChiselEnum { val idle, init, sweep, commit = Value }
  val state = RegInit(St.idle)

  val pmStore = Module(p.pathMetrics(p))
  val survMem = Module(p.survivors(p))
  val tb      = Module(new Traceback(p))
  val acs     = Module(new AcsUnit(p))

  val tbStart = RegInit(false.B)
  io.in.ready := state === St.idle && !tb.io.busy && !tbStart
  val accept   = io.in.fire

  val sweepIdx = RegInit(0.U(mw.W))
  val lastIdx  = sweepIdx === (s - 1).U
  val inSweep  = state === St.sweep
  val inCommit = state === St.commit

  switch(state) {
    is(St.idle)   { when(accept) { state := St.init } }
    is(St.init)   { state := St.sweep }
    is(St.sweep)  { when(lastIdx) { state := St.commit } }
    is(St.commit) { state := St.idle }
  }

  val rxSymQ = RegInit(0.U(p.symbolWidth.W))
  when(accept) { rxSymQ := io.in.bits }

  when(accept) { sweepIdx := 0.U }
    .elsewhen(inSweep && !lastIdx) { sweepIdx := sweepIdx + 1.U }

  // Survivor row for this symbol, one decision per swept state.
  val survRow = RegInit(VecInit(Seq.fill(s)(false.B)))
  when(accept) { survRow.foreach(_ := false.B) }
    .elsewhen(inSweep) { survRow(sweepIdx) := acs.io.surv }

  // Registered ACS output: the metric write and argmin run one cycle behind
  // the ACS; the last state's write lands on the COMMIT edge.
  val pmQ    = RegNext(acs.io.pm, 0.U)
  val idxQ   = RegNext(sweepIdx, 0.U)
  val pmVldQ = RegNext(inSweep, false.B)

  // Argmin over registered metrics, ties toward the later state. The *_f
  // values include the in-flight candidate (matters during COMMIT).
  val bestMetric  = RegInit(p.acs.infinity(p))
  val bestState   = RegInit(0.U(mw.W))
  val take        = pmVldQ && !p.acs.better(p, bestMetric, pmQ)
  val bestMetricF = Mux(take, pmQ, bestMetric)
  val bestStateF  = Mux(take, idxQ, bestState)
  when(accept) {
    bestMetric := p.acs.infinity(p)
    bestState  := 0.U
  }.elsewhen(take) {
    bestMetric := pmQ
    bestState  := idxQ
  }

  // One-time metric seed before the first sweep after reset.
  val initPending = RegInit(true.B)
  val initPulse   = RegInit(false.B)
  initPulse := false.B
  when(state === St.idle && accept && initPending) {
    initPulse   := true.B
    initPending := false.B
  }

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

  // Renormalization: if the best metric of the bank about to be read has its
  // MSB set, all of them do; clearing the MSB subtracts 2^(Wm-1).
  val normQ = RegInit(false.B)
  if (p.normalize) {
    when(inCommit) { normQ := bestMetricF(wm - 1) }
  } else {
    when(inCommit) { normQ := false.B }
  }
  def renorm(pm: UInt): UInt = if (p.normalize) Mux(normQ, Cat(0.U(1.W), pm(wm - 2, 0)), pm) else pm

  pmStore.io.init     := initPulse
  pmStore.io.rdIdx(0) := p0
  pmStore.io.rdIdx(1) := p1
  pmStore.io.wrEn     := pmVldQ
  pmStore.io.wrIdx(0) := idxQ
  pmStore.io.wrPm(0)  := pmQ
  pmStore.io.swap     := inCommit

  acs.io.pm0 := renorm(pmStore.io.rdPm(0))
  acs.io.pm1 := renorm(pmStore.io.rdPm(1))
  acs.io.bm0 := bm0
  acs.io.bm1 := bm1

  survMem.io.wrEn    := inCommit
  survMem.io.row     := survRow.asUInt
  survMem.io.rdTime  := tb.io.rdTime
  survMem.io.rdState := tb.io.rdState

  // Warm-up: the first traceback starts on the commit that fills row D-1.
  val warmCnt    = RegInit(0.U(p.warmWidth.W))
  val warmedUp   = RegInit(false.B)
  val warmTarget = (d - 1).U(p.warmWidth.W)
  warmCnt := warmCnt + inCommit.asUInt
  when(!warmedUp && inCommit && warmCnt === warmTarget) { warmedUp := true.B }

  // Traceback starts from the best state of the step committing now.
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
