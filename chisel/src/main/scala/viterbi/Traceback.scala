package viterbi

import chisel3._
import chisel3.util._

/** traceback_v2.v: one burst of exactly D steps per `start`, emitting the
  * oldest bit (decision depth D-1). PRIME and RUN both step using the
  * combinational survivor read of the current (time, state).
  */
class Traceback(p: ViterbiParams) extends Module {
  override def desiredName = s"Traceback_${p.name}"
  private val tw = p.timeWidth
  private val d  = p.tracebackDepth
  private val mw = p.stateWidth

  val io = IO(new Bundle {
    val start       = Input(Bool())
    val startTime   = Input(UInt(tw.W))
    val startState  = Input(UInt(mw.W))
    val forceState0 = Input(Bool())
    val rdTime      = Output(UInt(tw.W))
    val rdState     = Output(UInt(mw.W))
    val survBit     = Input(Bool())
    val busy        = Output(Bool())
    val out         = Valid(Bool())
  })

  object Tb extends ChiselEnum { val idle, prime, run = Value }
  val fsm      = RegInit(Tb.idle)
  val busy     = RegInit(false.B)
  val depth    = RegInit(0.U(tw.W))
  val tbTime   = RegInit(0.U(tw.W))
  val tbState  = RegInit(0.U(mw.W))
  val decValid = RegInit(false.B)
  val decBit   = RegInit(false.B)

  val timePrev = Mux(tbTime === 0.U, (d - 1).U(tw.W), tbTime - 1.U)
  // Predecessor: shift the survivor bit in at the MSB.
  val predState =
    if (mw == 1) io.survBit.asUInt else Cat(io.survBit, tbState(mw - 1, 1))

  decValid := false.B
  switch(fsm) {
    is(Tb.idle) {
      busy := false.B
      when(io.start) {
        busy    := true.B
        depth   := 0.U
        tbTime  := io.startTime
        tbState := Mux(io.forceState0, 0.U, io.startState)
        fsm     := Tb.prime
      }
    }
    is(Tb.prime) {
      tbState := predState
      tbTime  := timePrev
      depth   := 1.U
      fsm     := Tb.run
    }
    is(Tb.run) {
      tbState := predState
      tbTime  := timePrev
      depth   := depth + 1.U
      when(depth === (d - 1).U) {
        decBit   := tbState(0)
        decValid := true.B
        busy     := false.B
        fsm      := Tb.idle
      }
    }
  }

  io.rdTime    := tbTime
  io.rdState   := tbState
  io.busy      := busy
  io.out.valid := decValid
  io.out.bits  := decBit
}
