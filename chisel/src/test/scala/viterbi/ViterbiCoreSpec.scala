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
            soft: Option[Int] = None, maxBitErrors: Option[Int] = None): Unit = {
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
    maxBitErrors.foreach { max =>
      val errs = hw.take(n).zip(info).count { case (a, b) => a != b }
      val chan = hard.zip(noisy).count { case (a, b) => a != b }
      ViterbiCoreSpec.this.info(s"${p.name}: $chan channel errors, $errs decoded bit errors in $n bits")
      assert(errs <= max, s"${p.name}: $errs decoded bit errors (allowed $max)")
    }
  }

  val k7r4 = ViterbiParams(generatorsOctal = Seq("171", "133", "165", "117"))
  val k5r5 = ViterbiParams(k = 5, tracebackDepth = 24, generatorsOctal = Seq("25", "27", "33", "35", "37"))

  def legacy(p: ViterbiParams): ViterbiParams = ViterbiParams.legacy(p)

  // Default (modulo / shift-register PM / latch survivors) and legacy
  // (saturating / addressed flops) architectures on the same codes.
  for ((arch, a) <- Seq[(String, ViterbiParams => ViterbiParams)]("default" -> (p => p), "legacy" -> legacy)) {
    behavior of s"ViterbiCore ($arch architecture)"

    it should "decode a noiseless K=5 stream" in check(a(ViterbiParams.k5), 120, 0.0, 1)
    it should "match the model on a noisy K=5 stream" in check(a(ViterbiParams.k5), 400, 0.06, 2)
    it should "match the model on a noisy K=7 stream" in check(a(ViterbiParams.k7), 300, 0.05, 3)
    it should "match the model on a noisy K=3 stream" in check(a(ViterbiParams.k3), 300, 0.05, 4)
    it should "match the model for a rate-1/3 code (K=7, 133/171/165)" in
      check(a(ViterbiParams(generatorsOctal = Seq("133", "171", "165"))), 300, 0.05, 7)
    it should "match the model and correct errors at rate 1/4 (K=7)" in
      check(a(k7r4), 300, 0.10, 13, maxBitErrors = Some(0))
    it should "match the model with a non-power-of-two depth (K=5, D=21)" in
      check(a(ViterbiParams.k5.copy(tracebackDepth = 21)), 300, 0.05, 8)
  }

  behavior of "ViterbiCore (default architecture, more codes)"

  it should "match the model on a long noisy K=7 stream (many metric wraps)" in
    check(ViterbiParams.k7, 1500, 0.08, 16)
  it should "match the model on a noisy K=5 rate-1/3 stream" in
    check(ViterbiParams(k = 5, tracebackDepth = 24, generatorsOctal = Seq("25", "33", "37")), 400, 0.08, 17)
  it should "decode rate 1/4 (K=7, 171/133/165/117) noiselessly" in check(k7r4, 150, 0.0, 12)
  it should "match the model and correct errors at rate 1/5 (K=5, 25/27/33/35/37)" in
    check(k5r5, 400, 0.10, 14, maxBitErrors = Some(0))
  it should "match the model at rate 1/5 with 2-bit soft symbols (Wm=9)" in
    check(k5r5.copy(branchMetric = SoftDecision(2), metricWidth = 9), 300, 0.3, 15, soft = Some(2))
  it should "decode noiseless 3-bit soft symbols (K=5)" in
    check(ViterbiParams.k5.copy(branchMetric = SoftDecision(3)), 120, 0.0, 9, soft = Some(3))
  it should "match the model on noisy 3-bit soft symbols (K=5)" in
    check(ViterbiParams.k5.copy(branchMetric = SoftDecision(3)), 300, 0.3, 10, soft = Some(3))

  behavior of "ViterbiCore (hooks mixed across architectures)"

  it should "match the model: modulo metrics, flop banks, flop survivors" in
    check(legacy(ViterbiParams.k5).copy(acs = ModuloAcs, normalize = false, metricWidth = 0), 400, 0.08, 18)
  it should "match the model: saturating metrics, shift-register banks, latch survivors" in
    check(ViterbiParams.k5.copy(acs = SaturatingAcs, normalize = true, metricWidth = 8), 400, 0.08, 19)
  it should "match the model: modulo metrics, shift-register banks, flop survivors" in
    check(ViterbiParams.k7.copy(survivors = FlopCircularBuffer), 300, 0.06, 20)
  it should "match the model: modulo metrics, flop banks, latch survivors" in
    check(ViterbiParams.k7.copy(pathMetrics = FlopDoubleBank), 300, 0.06, 21)

  behavior of "ViterbiCore (legacy saturating metrics)"

  it should "match the model through many renormalizations (Wm=5)" in
    check(legacy(ViterbiParams.k5).copy(metricWidth = 5), 600, 0.1, 5)
  it should "match the model with normalization off (Wm=6)" in
    check(legacy(ViterbiParams.k5).copy(metricWidth = 6, normalize = false), 400, 0.1, 6)
  it should "match the model on noisy 3-bit soft symbols (K=5, Wm=10)" in
    check(legacy(ViterbiParams.k5).copy(branchMetric = SoftDecision(3), metricWidth = 10), 300, 0.3, 10, soft = Some(3))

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

  "ViterbiParams" should "accept rate 1/2 to 1/8 and reject the rest" in {
    val polys = Seq("171", "133", "165", "117", "135", "157", "123", "147", "175")
    for (n <- 2 to 8) {
      val p = ViterbiParams(generatorsOctal = polys.take(n))
      assert(p.symbolWidth == n && p.bmWidth == chisel3.util.log2Ceil(n + 1))
      circt.stage.ChiselStage.emitCHIRRTL(new ViterbiCore(p))
    }
    assertThrows[IllegalArgumentException](ViterbiParams(generatorsOctal = polys.take(1)))
    assertThrows[IllegalArgumentException](ViterbiParams(generatorsOctal = polys))
  }

  it should "keep the legacy symbol layout and extend it for n >= 4" in {
    val p = ViterbiParams(k = 3, generatorsOctal = Seq("1", "2", "4", "1", "2"))
    // reg = {pred, b}; G=1 taps b, G=2 taps pred(0), G=4 taps pred(1).
    // pred = 0b10, b = 1: c0 = 1, c1 = 0, c2 = 1, c3 = 1, c4 = 0.
    assert(p.expectedSymbol(pred = 2, b = 1) == ((1 << 1) | (0 << 0) | (1 << 2) | (1 << 3) | (0 << 4)))
    assert(ViterbiParams.k7.expectedSymbol(0, 1) == 3) // 171,133 both tap b
  }

  it should "derive the minimum metric width and reject smaller ones" in {
    assert(ViterbiParams.k7.minMetricWidth == 6 && ViterbiParams.k7.pmWidth == 6) // modulo: 16 > 6*2
    assert(k7r4.minMetricWidth == 7)                                              // modulo: 32 > 6*4
    assert(ViterbiParams(generatorsOctal = Seq("133", "171", "165")).pmWidth == 7) // 32 > 6*3
    assert(legacy(ViterbiParams.k7).minMetricWidth == 5)                          // sat: 7*2 <= 16
    assert(legacy(k7r4).minMetricWidth == 6)                                      // sat: 7*4 <= 32
    assert(legacy(ViterbiParams.k5).copy(normalize = false).minMetricWidth == 4)  // sat: 5*2 < 16
    val e = intercept[IllegalArgumentException](ViterbiParams.k7.copy(metricWidth = 5))
    assert(e.getMessage.contains("need at least 6"))
    assertThrows[IllegalArgumentException](k7r4.copy(metricWidth = 6))
    assertThrows[IllegalArgumentException](legacy(ViterbiParams.k7).copy(branchMetric = SoftDecision(4))) // 7*30 > 128
  }

  "TinyTapeoutTop" should "elaborate for rate 1/4 and 1/5 and reject 1/7" in {
    circt.stage.ChiselStage.emitSystemVerilog(new TinyTapeoutTop(k7r4))
    circt.stage.ChiselStage.emitSystemVerilog(new TinyTapeoutTop(k5r5))
    assertThrows[IllegalArgumentException](circt.stage.ChiselStage.emitCHIRRTL(new TinyTapeoutTop(
      ViterbiParams(k = 5, tracebackDepth = 24, generatorsOctal = Seq("25", "27", "33", "35", "37", "23", "31")))))
  }

  "ViterbiParams" should "default to the taped-out architecture" in {
    val p = ViterbiParams()
    assert(p.acs == ModuloAcs && p.pathMetrics == ShiftRegisterPmBank && p.survivors == LatchArraySurvivors)
    assert(!p.normalize && p.pmWidth == 6)
    val l = legacy(p)
    assert(l.acs == SaturatingAcs && l.pathMetrics == FlopDoubleBank && l.survivors == FlopCircularBuffer)
    assert(l.normalize && l.pmWidth == 8)
  }
}
