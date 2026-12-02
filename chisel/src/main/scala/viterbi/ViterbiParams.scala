package viterbi

import chisel3.util.log2Ceil

/** Configuration of one Viterbi decoder instance.
  *
  * The defaults reproduce the taped-out architecture (asic-gf180-k7-opt,
  * 82d8bdd): K=7, D=32, rate 1/2, (171,133) octal, modulo path metrics of the
  * smallest safe width (6 bits here), shift-register path-metric banks, a
  * latch-array survivor memory, one radix-2 ACS per cycle, hard-decision
  * Hamming branch metrics. [[ViterbiParams.legacy]] selects the earlier
  * architecture (asic-gf180-k7-3x4: 8-bit saturating metrics with
  * renormalization, addressed flop banks, flop survivor buffer).
  *
  * Encoder convention (shared with the RTL, the cocotb tests and the FPGA
  * demo): reg = {state, bit_in}, state(0) is the newest bit,
  * c_i = parity(reg & G_i), and the symbol is (c0 << 1) | c1 for rate 1/2.
  * For rate 1/n the symbol is n bits wide: G0 -> bit 1, G1 -> bit 0, and
  * Gi -> bit i for i >= 2 (the legacy rate-1/2 and 1/3 layout extended;
  * see [[ViterbiParams.symbolBitOf]]).
  *
  * @param k               constraint length (S = 2^(k-1) states)
  * @param tracebackDepth  D: survivor rows kept and traceback steps per decoded bit
  * @param generatorsOctal one generator polynomial per coded bit (rate 1/n, 2 <= n <= 8),
  *                        octal digits, tap i of the polynomial multiplies reg(i)
  * @param metricWidth     Wm, path metric width; 0 (default) picks
  *                        [[ViterbiParams.minMetricWidth]], anything else must be at
  *                        least that (rule in [[AcsArithmetic]])
  * @param normalize       saturating metrics only: subtract 2^(Wm-1) from every
  *                        metric once all have their MSB set
  * @param acs             ACS arithmetic (modulo or saturating)
  * @param branchMetric    branch metric unit; also fixes the received symbol width
  * @param pathMetrics     path-metric storage implementation
  * @param survivors       survivor storage implementation
  * @param acsUnits        ACS units per cycle (only 1 implemented)
  * @param radix           trellis radix (only 2 implemented)
  * @param debugTaps       expose the trellis capture taps of viterbi_core.v
  * @param tag             suffix added to every module name, so several
  *                        configurations can share one Verilog compile
  */
case class ViterbiParams(
  k:               Int                 = 7,
  tracebackDepth:  Int                 = 32,
  generatorsOctal: Seq[String]         = Seq("171", "133"),
  metricWidth:     Int                 = 0,
  normalize:       Boolean             = false,
  acs:             AcsArithmetic       = ModuloAcs,
  branchMetric:    BranchMetricImpl    = HardHamming,
  pathMetrics:     PathMetricStoreImpl = ShiftRegisterPmBank,
  survivors:       SurvivorStoreImpl   = LatchArraySurvivors,
  acsUnits:        Int                 = 1,
  radix:           Int                 = 2,
  debugTaps:       Boolean             = false,
  tag:             Option[String]      = None) {

  require(k >= 2, "K must be at least 2")
  require(tracebackDepth >= 2, "traceback depth D must be at least 2")
  require(rate >= 2 && rate <= ViterbiParams.maxRate,
    s"rate 1/n needs 2 <= n <= ${ViterbiParams.maxRate} generator polynomials, got ${rate}")
  require(generators.forall(g => g > 0 && g < (1 << k)), s"each generator must fit in K=$k bits")
  require(metricWidth == 0 || metricWidth >= minMetricWidth,
    s"metricWidth=$metricWidth is too small for K=$k, rate 1/$rate, ${branchMetric} " +
      s"(largest branch metric ${maxBranchMetric}) with ${acs}" +
      (if (acs.supportsNormalization) s", normalize=$normalize" else "") +
      s": need at least $minMetricWidth (${acs.metricWidthRule})")

  // Hooks that exist but have only the current architecture behind them.
  // TODO(acsUnits): P > 1 ACS units sweep S/P destination states per cycle;
  //   PathMetricStoreIO and the survivor row write already carry P lanes.
  require(acsUnits == 1, "only one ACS unit per cycle is implemented (see TODO in ViterbiParams)")
  // TODO(radix): radix-4 would fold two trellis steps per sweep (4 predecessors,
  //   2-bit survivors, symbol pairs); needs a radix-4 ACS and a traceback that
  //   steps two bits per row.
  require(radix == 2, "only radix-2 is implemented (see TODO in ViterbiParams)")

  def rate:          Int      = generatorsOctal.size
  def generators:    Seq[Int] = generatorsOctal.map(Integer.parseInt(_, 8))
  def m:             Int      = k - 1
  def numStates:     Int      = 1 << m
  /** Width of a state index (viterbi_core.v uses $clog2(S) = M). */
  def stateWidth:    Int      = m
  /** viterbi_core.v TIME_W: (D>1) ? $clog2(D) : 1 */
  def timeWidth:     Int      = math.max(1, log2Ceil(tracebackDepth))
  def warmWidth:     Int      = timeWidth + 1
  def symbolWidth:   Int      = branchMetric.symbolWidth(this)
  def bmWidth:       Int      = branchMetric.metricWidth(this)
  /** Largest value one branch metric can take (n for hard decision). */
  def maxBranchMetric: Int    = branchMetric.maxMetric(this)
  /** Smallest metricWidth the chosen arithmetic accepts for this code. */
  def minMetricWidth:  Int    = acs.minMetricWidth(this)
  /** The path metric width actually built (metricWidth, or the minimum if 0). */
  def pmWidth:         Int    = if (metricWidth == 0) minMetricWidth else metricWidth

  /** Which bit of the symbol carries generator g, for any rate 1/n:
    * G0 -> bit 1, G1 -> bit 0 (sym = (c0<<1)|c1 as in expected_bits.v),
    * Gi -> bit i for i >= 2. Rate 1/2 and 1/3 are unchanged from the Verilog.
    */
  def symbolBitOf(g: Int): Int = g match {
    case 0 => 1
    case 1 => 0
    case n => n
  }

  /** Expected hard symbol for predecessor state `pred` and input bit `b`. */
  def expectedSymbol(pred: Int, b: Int): Int = {
    val reg = (pred << 1) | (b & 1)
    generators.zipWithIndex.map { case (gen, i) =>
      Integer.bitCount(reg & gen) % 2 << symbolBitOf(i)
    }.sum
  }

  /** Short name used for module names and output directories. */
  def name: String = tag.getOrElse(
    s"K${k}_D${tracebackDepth}_G${generatorsOctal.mkString("_")}_W$pmWidth" +
      (if (normalize || !acs.supportsNormalization) "" else "_nonorm") + branchMetric.suffix + acs.suffix +
      pathMetrics.suffix + survivors.suffix)
}

object ViterbiParams {
  val maxRate = 8

  /** The earlier architecture (asic-gf180-k7-3x4) for any code: 8-bit
    * saturating metrics with renormalization, addressed flop banks seeded at
    * the first symbol, flop survivor buffer written at COMMIT. */
  def legacy(p: ViterbiParams): ViterbiParams = p.copy(
    metricWidth = 8, normalize = true, acs = SaturatingAcs,
    pathMetrics = FlopDoubleBank, survivors = FlopCircularBuffer)

  /** The configurations test/Makefile selects with TB_K (plus the plain default). */
  val k3:        ViterbiParams = ViterbiParams(k = 3, tracebackDepth = 12, generatorsOctal = Seq("7", "5"))
  val k5:        ViterbiParams = ViterbiParams(k = 5, tracebackDepth = 24, generatorsOctal = Seq("23", "35"))
  val k7:        ViterbiParams = ViterbiParams()
  val k7d42:     ViterbiParams = ViterbiParams(tracebackDepth = 42)
  /** TT tops behind the tt_um_ashvin_viterbi shim (current architecture). */
  val ttVariants: Seq[ViterbiParams] = Seq(k7, k5, k7d42, k3)
  /** The same codes in the legacy architecture (checked against the old RTL). */
  val legacyTtVariants: Seq[ViterbiParams] = ttVariants.map(legacy)
}
