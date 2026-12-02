package viterbi

import chisel3._
import chisel3.util._

/** Branch metric hook: computes the cost of hypothesising `expected` (a hard
  * RATE-bit codeword) when `rx` was received. The implementation also decides
  * how wide a received symbol is, so soft decision only changes this object.
  */
trait BranchMetricImpl {
  /** Width of one received symbol on the core's input port. */
  def symbolWidth(p: ViterbiParams): Int
  /** Largest metric [[apply]] can return. */
  def maxMetric(p: ViterbiParams): Int
  /** Width of the metric produced by [[apply]]. */
  def metricWidth(p: ViterbiParams): Int = log2Ceil(maxMetric(p) + 1)
  /** Combinational metric; `expected` is RATE bits laid out like expected_bits.v. */
  def apply(p: ViterbiParams, rx: UInt, expected: UInt): UInt
  def suffix: String = ""
}

/** Hard decision: Hamming distance over the n coded bits (ham2.v / ham3.v,
  * branch_metric.v), log2Ceil(n+1) bits wide (Wb=2 for rate 1/2 and 1/3). */
case object HardHamming extends BranchMetricImpl {
  def symbolWidth(p: ViterbiParams): Int = p.rate
  def maxMetric(p: ViterbiParams): Int = p.rate
  def apply(p: ViterbiParams, rx: UInt, expected: UInt): UInt =
    PopCount(rx ^ expected).pad(metricWidth(p))(metricWidth(p) - 1, 0)
}

/** Soft decision with `bits`-bit unsigned confidence per coded bit
  * (0 = strong '0', 2^bits-1 = strong '1'). The received symbol packs RATE
  * fields, field i holding the coded bit that expected_bits puts in bit i.
  *
  * The metric is the L1 distance sum_i |rx_i - (exp_i ? max : 0)|. This
  * elaborates, but nothing drives it yet: the TT top and the MMIO wrapper
  * carry hard symbols, and the cocotb suite is hard-decision only.
  * TODO(soft): widen the TT/MMIO symbol paths. ViterbiParams checks that
  *   metricWidth covers the larger branch metrics (rule in AcsArithmetic).
  */
case class SoftDecision(bits: Int) extends BranchMetricImpl {
  require(bits >= 2, "use HardHamming for 1-bit symbols")
  def symbolWidth(p: ViterbiParams): Int = p.rate * bits
  def maxMetric(p: ViterbiParams): Int = p.rate * ((1 << bits) - 1)
  def apply(p: ViterbiParams, rx: UInt, expected: UInt): UInt = {
    val max = ((1 << bits) - 1).U(bits.W)
    val dists = (0 until p.rate).map { i =>
      val r = rx((i + 1) * bits - 1, i * bits)
      Mux(expected(i), max - r, r).pad(metricWidth(p))
    }
    dists.reduce(_ +& _)(metricWidth(p) - 1, 0)
  }
  override def suffix: String = s"_soft$bits"
}
