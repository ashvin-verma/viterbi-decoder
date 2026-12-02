package viterbi

import chisel3.util.log2Ceil

/** Configuration of one Viterbi decoder instance.
  *
  * The defaults reproduce `src/` on the asic-gf180-k7-3x4 branch: K=7, D=32,
  * rate 1/2, (171,133) octal, 8-bit saturating metrics with renormalization,
  * one radix-2 ACS per cycle, flop path-metric banks, flop survivor buffer,
  * hard-decision Hamming branch metrics.
  *
  * Encoder convention (shared with the RTL, the cocotb tests and the FPGA
  * demo): reg = {state, bit_in}, state(0) is the newest bit,
  * c_i = parity(reg & G_i), and the symbol is (c0 << 1) | c1 (see
  * [[ViterbiParams.symbolBitOf]] for rate 3).
  *
  * @param k               constraint length (S = 2^(k-1) states)
  * @param tracebackDepth  D: survivor rows kept and traceback steps per decoded bit
  * @param generatorsOctal one generator polynomial per coded bit, octal digits,
  *                        tap i of the polynomial multiplies reg(i)
  * @param metricWidth     Wm, path metric width
  * @param normalize       subtract 2^(Wm-1) from every metric once all have their MSB set
  * @param acs             ACS arithmetic (saturating today, modulo planned)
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
  metricWidth:     Int                 = 8,
  normalize:       Boolean             = true,
  acs:             AcsArithmetic       = SaturatingAcs,
  branchMetric:    BranchMetricImpl    = HardHamming,
  pathMetrics:     PathMetricStoreImpl = FlopDoubleBank,
  survivors:       SurvivorStoreImpl   = FlopCircularBuffer,
  acsUnits:        Int                 = 1,
  radix:           Int                 = 2,
  debugTaps:       Boolean             = false,
  tag:             Option[String]      = None) {

  require(k >= 2, "K must be at least 2")
  require(tracebackDepth >= 2, "traceback depth D must be at least 2")
  require(rate >= 2, "rate 1/n needs n >= 2 generator polynomials")
  require(generators.forall(g => g > 0 && g < (1 << k)), s"each generator must fit in K=$k bits")
  require(metricWidth >= 2)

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

  /** Which bit of the symbol carries generator g. expected_bits.v puts G0 in
    * bit 1 and G1 in bit 0 (sym = (c0<<1)|c1); G2 and beyond keep their index.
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
    s"K${k}_D${tracebackDepth}_G${generatorsOctal.mkString("_")}_W$metricWidth" +
      (if (normalize) "" else "_nonorm") + branchMetric.suffix + acs.suffix +
      pathMetrics.suffix + survivors.suffix)
}

object ViterbiParams {
  /** The configurations test/Makefile selects with TB_K (plus the plain default). */
  val k3:        ViterbiParams = ViterbiParams(k = 3, tracebackDepth = 12, generatorsOctal = Seq("7", "5"))
  val k5:        ViterbiParams = ViterbiParams(k = 5, tracebackDepth = 24, generatorsOctal = Seq("23", "35"))
  val k7:        ViterbiParams = ViterbiParams()
  val k7d42:     ViterbiParams = ViterbiParams(tracebackDepth = 42)
  val ttVariants: Seq[ViterbiParams] = Seq(k7, k5, k7d42, k3)
}
