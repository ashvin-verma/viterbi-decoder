package viterbi

import chisel3._
import chisel3.simulator.EphemeralSimulator._
import org.scalatest.flatspec.AnyFlatSpec
import scala.util.Random

/** ChiselSim (Verilator) tests of ViterbiCore against ReferenceModel: the
  * hardware must reproduce the model bit for bit, with channel errors, and
  * a noiseless stream must decode to the transmitted bits.
  */
class ViterbiCoreSpec extends AnyFlatSpec {

  /** Drives `syms` through the core; returns every decoded bit. */
  def runCore(p: ViterbiParams, syms: Seq[Int], forceState0: Boolean = false): Seq[Int] = {
    var out = Vector.empty[Int]
    simulate(new ViterbiCore(p)) { dut =>
      dut.io.in.valid.poke(false.B)
      dut.io.in.bits.poke(0.U)
      dut.io.forceState0.poke(forceState0.B)
      dut.reset.poke(true.B)
      dut.clock.step(3)
      dut.reset.poke(false.B)

      def tick(): Unit = {
        if (dut.io.out.valid.peek().litToBoolean)
          out :+= (if (dut.io.out.bits.peek().litToBoolean) 1 else 0)
        dut.clock.step()
      }
      val timeout = 4 * (p.numStates + p.tracebackDepth + 10)
      for (sym <- syms) {
        var waited = 0
        while (!dut.io.in.ready.peek().litToBoolean) {
          tick(); waited += 1
          assert(waited < timeout, "in.ready never asserted")
        }
        dut.io.in.valid.poke(true.B)
        dut.io.in.bits.poke(sym.U)
        tick()
        dut.io.in.valid.poke(false.B)
      }
      for (_ <- 0 until 2 * (p.numStates + p.tracebackDepth + 10)) tick()
    }
    out
  }

  def check(p: ViterbiParams, n: Int, errorRate: Double, seed: Int,
            soft: Option[Int] = None, normCheck: Boolean = false): Unit = {
    val rnd  = new Random(seed)
    val info = Seq.fill(n)(rnd.nextInt(2))
    val hard = ReferenceModel.encode(p.copy(branchMetric = HardHamming), info) ++
      Seq.fill(p.tracebackDepth - 1)(0)
    val noisy = hard.map { s =>
      if (rnd.nextDouble() < errorRate) s ^ (1 << rnd.nextInt(p.rate)) else s
    }
    val syms = soft match {
      case Some(q) =>
        // Soft symbols: full-confidence codeword plus bounded noise per field.
        val max = (1 << q) - 1
        noisy.map { s =>
          (0 until p.rate).map { i =>
            val ideal = if (((s >> i) & 1) == 1) max else 0
            val noise = if (errorRate > 0) rnd.nextInt(max / 2 + 1) else 0
            val v     = if (ideal == max) ideal - noise else ideal + noise
            v << (i * q)
          }.sum
        }
      case None => noisy
    }
    val model = ReferenceModel.decode(p, syms)
    val hw    = runCore(p, syms)
    assert(hw == model, s"${p.name}: hardware differs from the reference model " +
      s"(first mismatch at ${hw.zip(model).indexWhere { case (a, b) => a != b }}, " +
      s"lengths ${hw.size}/${model.size})")
    assert(hw.size == syms.size - p.tracebackDepth + 1)
    if (errorRate == 0.0)
      assert(hw.take(n) == info, s"${p.name}: noiseless stream did not decode")
  }

  behavior of "ViterbiCore"

  it should "decode a noiseless K=5 stream" in check(ViterbiParams.k5, 120, 0.0, 1)
  it should "match the model on a noisy K=5 stream" in check(ViterbiParams.k5, 400, 0.06, 2)
  it should "match the model on a noisy K=7 stream (default config)" in check(ViterbiParams.k7, 300, 0.05, 3)
  it should "match the model on a noisy K=3 stream" in check(ViterbiParams.k3, 300, 0.05, 4)
  it should "match the model through many renormalizations (Wm=5)" in
    check(ViterbiParams.k5.copy(metricWidth = 5), 600, 0.1, 5)
  it should "match the model with normalization off (Wm=6, saturating)" in
    check(ViterbiParams.k5.copy(metricWidth = 6, normalize = false), 400, 0.1, 6)
  it should "match the model for a rate-1/3 code (K=7, 133/171/165)" in
    check(ViterbiParams(generatorsOctal = Seq("133", "171", "165")), 300, 0.05, 7)
  it should "match the model with a non-power-of-two depth (K=5, D=21)" in
    check(ViterbiParams.k5.copy(tracebackDepth = 21), 300, 0.05, 8)
  it should "decode noiseless 3-bit soft symbols (K=5)" in
    check(ViterbiParams.k5.copy(branchMetric = SoftDecision(3)), 120, 0.0, 9, soft = Some(3))
  it should "match the model on noisy 3-bit soft symbols (K=5, Wm=10)" in
    check(ViterbiParams.k5.copy(branchMetric = SoftDecision(3), metricWidth = 10), 300, 0.3, 10, soft = Some(3))

  "ViterbiStream" should "deliver every decoded bit through small FIFOs with a slow reader" in {
    val sp   = ViterbiStreamParams(core = ViterbiParams.k5, symbolDepth = 4, bitDepth = 3)
    val p    = sp.core
    val rnd  = new Random(11)
    val info = Seq.fill(200)(rnd.nextInt(2))
    val syms = ReferenceModel.encode(p, info).map(s => if (rnd.nextDouble() < 0.05) s ^ 1 else s) ++
      Seq.fill(p.tracebackDepth - 1)(0)
    val model = ReferenceModel.decode(p, syms)
    var got   = Vector.empty[Int]
    simulate(new ViterbiStream(sp)) { dut =>
      dut.reset.poke(true.B); dut.clock.step(2); dut.reset.poke(false.B)
      dut.io.forceState0.poke(false.B)
      dut.io.softReset.poke(false.B)
      var i = 0
      var cycles = 0
      while ((i < syms.size || got.size < model.size) && cycles < 200000) {
        dut.io.sym.valid.poke((i < syms.size).B)
        dut.io.sym.bits.poke((if (i < syms.size) syms(i) else 0).U)
        // Reader drains only now and then, so the bit FIFO fills up.
        val pop = rnd.nextInt(200) == 0
        dut.io.bit.ready.poke(pop.B)
        if (i < syms.size && dut.io.sym.ready.peek().litToBoolean) i += 1
        if (pop && dut.io.bit.valid.peek().litToBoolean)
          got :+= (if (dut.io.bit.bits.peek().litToBoolean) 1 else 0)
        dut.clock.step()
        cycles += 1
      }
      assert(dut.io.status.idle.peek().litToBoolean || got.size == model.size)
    }
    assert(got == model)
  }

  "Planned variants" should "fail elaboration with a pointer to their TODO" in {
    for (p <- Seq(ViterbiParams.k5.copy(pathMetrics = ShiftRegisterPmBank),
                  ViterbiParams.k5.copy(survivors = LatchArraySurvivors))) {
      assertThrows[NotImplementedError](circt.stage.ChiselStage.emitCHIRRTL(new ViterbiCore(p)))
    }
    assertThrows[IllegalArgumentException](
      circt.stage.ChiselStage.emitCHIRRTL(new ViterbiCore(ViterbiParams.k5.copy(acs = ModuloAcs, metricWidth = 6, normalize = false))))
  }
}
