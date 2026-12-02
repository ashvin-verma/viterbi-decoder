package viterbi.chipyard

import chisel3._
import chisel3.util._
import org.chipsalliance.cde.config.{Config, Field, Parameters}
import freechips.rocketchip.diplomacy.AddressSet
import freechips.rocketchip.resources.SimpleDevice
import freechips.rocketchip.prci._
import freechips.rocketchip.regmapper.{RegField, RegFieldDesc, RegWriteFn}
import freechips.rocketchip.subsystem.{BaseSubsystem, PBUS}
import freechips.rocketchip.tilelink._
import org.chipsalliance.diplomacy.lazymodule.LazyModule

import viterbi.{ViterbiParams, ViterbiStream, ViterbiStreamParams}

/** Viterbi decoder as a TileLink MMIO peripheral (Chipyard GCD style).
  *
  * Register map (byte offsets from `address`, 32-bit registers):
  *
  *  0x00 STATUS  r  [0] symbol FIFO has space  [1] decoded bit available
  *                  [2] idle (no symbol queued or in the core)
  *  0x04 CTRL    rw [0] force_state0 (trace back from state 0: tail-terminated frames)
  *               w  [1] write 1: soft reset (clears FIFOs, re-seeds path metrics)
  *  0x08 SYM     w  push one received symbol (low n bits for rate 1/n, laid out as
  *                  in ViterbiParams.symbolBitOf; n*q bits soft, at most 32);
  *                  the write stalls while the symbol FIFO is full
  *  0x0C BIT     r  pop one decoded bit (bit 0); the read stalls while the FIFO
  *                  is empty, so poll STATUS[1] first
  *  0x10 COUNT   r  [15:0] symbols queued  [31:16] decoded bits queued
  *  0x14 INFO    r  [7:0] K  [15:8] D  [19:16] RATE  [27:20] Wm  [28] NORM
  *
  * Bits come out in symbol order; the first D-1 symbols after a reset
  * produce no bit (decision depth D-1), so flush a frame with D-1 extra symbols.
  */
case class ViterbiMMIOParams(
  address:     BigInt        = 0x5000,
  core:        ViterbiParams = ViterbiParams(),
  symbolDepth: Int           = 64,
  bitDepth:    Int           = 64) {
  require(core.symbolWidth <= 32,
    s"SYM is a 32-bit register: rate 1/${core.rate} with ${core.branchMetric} needs ${core.symbolWidth} bits")
}

case object ViterbiKey extends Field[Option[ViterbiMMIOParams]](None)

class ViterbiTL(params: ViterbiMMIOParams, beatBytes: Int)(implicit p: Parameters)
    extends ClockSinkDomain(ClockSinkParameters())(p) {
  val device = new SimpleDevice("viterbi", Seq("ashvin,viterbi"))
  val node = TLRegisterNode(Seq(AddressSet(params.address, 0x1000 - 1)), device, "reg/control", beatBytes = beatBytes)

  override lazy val module = new ViterbiImpl
  class ViterbiImpl extends Impl {
    withClockAndReset(clock, reset) {
      val cp     = params.core
      val stream = Module(new ViterbiStream(ViterbiStreamParams(cp, params.symbolDepth, params.bitDepth)))

      val force     = RegInit(false.B)
      val softReset = WireDefault(false.B)
      stream.io.forceState0 := force
      stream.io.softReset   := softReset

      val bitOut = Wire(Decoupled(UInt(1.W)))
      bitOut.valid      := stream.io.bit.valid
      bitOut.bits       := stream.io.bit.bits
      stream.io.bit.ready := bitOut.ready

      val status = Cat(stream.io.status.idle, stream.io.bit.valid, stream.io.sym.ready)
      val count  = Cat(stream.io.status.bitCount.pad(16), stream.io.status.symCount.pad(16))
      val info   = Cat((if (cp.acs == viterbi.ModuloAcs) 1 else 0).U(1.W), (if (cp.normalize) 1 else 0).U(1.W), cp.pmWidth.U(8.W), cp.rate.U(4.W),
                       cp.tracebackDepth.U(8.W), cp.k.U(8.W))

      node.regmap(
        0x00 -> Seq(RegField.r(3, status, RegFieldDesc("status", "fifo/idle flags", volatile = true))),
        0x04 -> Seq(
          RegField(1, force, RegFieldDesc("force_state0", "traceback from state 0")),
          RegField.w(1, RegWriteFn((valid, data) => { when(valid && data(0)) { softReset := true.B }; true.B }),
                     RegFieldDesc("soft_reset", "write 1 to clear the decoder"))),
        0x08 -> Seq(RegField.w(cp.symbolWidth, stream.io.sym, RegFieldDesc("sym", "symbol FIFO push"))),
        0x0C -> Seq(RegField.r(1, bitOut, RegFieldDesc("bit", "decoded bit FIFO pop", volatile = true))),
        0x10 -> Seq(RegField.r(32, count, RegFieldDesc("count", "FIFO occupancy", volatile = true))),
        0x14 -> Seq(RegField.r(30, info, RegFieldDesc("info", "K, D, RATE, Wm, NORM, MOD")))
      )
    }
  }
}

/** Mix into Chipyard's DigitalTop: `with viterbi.chipyard.CanHavePeripheryViterbi`. */
trait CanHavePeripheryViterbi { this: BaseSubsystem =>
  private val pbus = locateTLBusWrapper(PBUS)

  val viterbi = p(ViterbiKey).map { params =>
    val v = LazyModule(new ViterbiTL(params, pbus.beatBytes)(p))
    v.clockNode := pbus.fixedClockNode
    pbus.coupleTo("viterbi") {
      TLInwardClockCrossingHelper("viterbi_crossing", v, v.node)(SynchronousCrossing()) :=
        TLFragmenter(pbus.beatBytes, pbus.blockBytes) := _
    }
    v
  }
}

/** Config fragment: `new viterbi.chipyard.WithViterbi() ++ new RocketConfig`. */
class WithViterbi(
  address: BigInt        = 0x5000,
  core:    ViterbiParams = ViterbiParams(),
  symbolDepth: Int       = 64,
  bitDepth:    Int       = 64) extends Config((site, here, up) => {
  case ViterbiKey => Some(ViterbiMMIOParams(address, core, symbolDepth, bitDepth))
})
