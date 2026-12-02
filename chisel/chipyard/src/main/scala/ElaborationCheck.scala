package viterbi.chipyard

import chisel3._
import org.chipsalliance.cde.config.Parameters
import org.chipsalliance.diplomacy.lazymodule.{LazyModule, LazyModuleImp}
import org.chipsalliance.diplomacy.nodes.MonitorsEnabled
import freechips.rocketchip.prci.{ClockSourceNode, ClockSourceParameters}
import freechips.rocketchip.tilelink.{TLClientNode, TLFragmenter, TLMasterParameters, TLMasterPortParameters}

/** Elaboration check without Chipyard: an external TileLink master port
  * drives ViterbiTL through a TLFragmenter (as on the pbus), with a local
  * clock source. It exercises the diplomacy wiring and the regmap and emits
  * the peripheral as Verilog with a plain TL-UL/UH port; it is not a
  * functional test.
  *
  *   sbt "runMain viterbi.chipyard.ElaborateViterbiTL [outDir]"
  */
class ViterbiTLHarness(implicit p: Parameters) extends LazyModule {
  val beatBytes = 8
  val master = TLClientNode(Seq(TLMasterPortParameters.v1(Seq(TLMasterParameters.v1("tb")))))
  val vit    = LazyModule(new ViterbiTL(ViterbiMMIOParams(), beatBytes))
  val clkSrc = ClockSourceNode(Seq(ClockSourceParameters()))
  vit.clockNode := clkSrc
  vit.node := TLFragmenter(beatBytes, 64) := master

  lazy val module = new LazyModuleImp(this) {
    val tl = master.makeIOs()
    clkSrc.out.head._1.clock := clock
    clkSrc.out.head._1.reset := reset
  }
}

object ElaborateViterbiTL extends App {
  implicit val p: Parameters = Parameters.empty.alterPartial { case MonitorsEnabled => false }
  val out = args.headOption.getOrElse("generated/chipyard")
  // One file, including the inline latch-array BlackBox (viterbi.Emit.emit).
  viterbi.Emit.write(java.nio.file.Paths.get(out, "ViterbiTLHarness.sv"),
    viterbi.Emit.emit(LazyModule(new ViterbiTLHarness).module))
  println(s"wrote $out")
}
