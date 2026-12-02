package viterbi

import chisel3._
import chisel3.util._

/** Bus-agnostic streaming wrapper used by the Chipyard MMIO peripheral:
  * symbol FIFO -> ViterbiCore -> decoded-bit FIFO, with a soft reset.
  *
  * The core's output has no back-pressure, so a symbol only enters the core
  * while the bit FIFO can take the bit it will produce: at most one bit is in
  * flight (the core does not accept the next symbol until the traceback that
  * emits it is done), and that bit can land in the same cycle as the next
  * accept, hence the `count < depth - 1` gate.
  */
case class ViterbiStreamParams(
  core:        ViterbiParams = ViterbiParams(),
  symbolDepth: Int           = 64,
  bitDepth:    Int           = 64) {
  require(symbolDepth >= 2 && bitDepth >= 2)
}

class ViterbiStreamStatus(sp: ViterbiStreamParams) extends Bundle {
  val symCount = UInt(log2Ceil(sp.symbolDepth + 1).W)
  val bitCount = UInt(log2Ceil(sp.bitDepth + 1).W)
  /** Symbol FIFO empty, core idle and no traceback pending. */
  val idle     = Bool()
}

class ViterbiStream(val sp: ViterbiStreamParams) extends Module {
  private val p = sp.core
  override def desiredName = s"ViterbiStream_${p.name}"

  val io = IO(new Bundle {
    val sym         = Flipped(Decoupled(UInt(p.symbolWidth.W)))
    val bit         = Decoupled(Bool())
    val forceState0 = Input(Bool())
    /** Clears both FIFOs and the decoder state (path metrics re-seed). */
    val softReset   = Input(Bool())
    val status      = Output(new ViterbiStreamStatus(sp))
  })

  val localReset = (reset.asBool || io.softReset)
  val symQ = withReset(localReset) { Module(new Queue(UInt(p.symbolWidth.W), sp.symbolDepth)) }
  val bitQ = withReset(localReset) { Module(new Queue(Bool(), sp.bitDepth)) }
  val core = withReset(localReset) { Module(new ViterbiCore(p)) }

  symQ.io.enq <> io.sym
  val room = bitQ.io.count < (sp.bitDepth - 1).U
  core.io.in.valid    := symQ.io.deq.valid && room
  core.io.in.bits     := symQ.io.deq.bits
  symQ.io.deq.ready   := core.io.in.ready && room
  core.io.forceState0 := io.forceState0

  bitQ.io.enq.valid := core.io.out.valid
  bitQ.io.enq.bits  := core.io.out.bits
  // Cannot fire by construction (see the class comment).
  assert(!core.io.out.valid || bitQ.io.enq.ready, "decoded-bit FIFO overflow")
  io.bit <> bitQ.io.deq

  // The core is idle when it accepts symbols and nothing is queued; its
  // in.ready is low during the sweep and the traceback.
  io.status.symCount := symQ.io.count
  io.status.bitCount := bitQ.io.count
  io.status.idle     := !symQ.io.deq.valid && core.io.in.ready
}
