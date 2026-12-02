package viterbi

import chisel3._
import chisel3.util._

/** Path-metric arithmetic hook. The core only uses metrics through these
  * functions: [[ModuloAcs]] (default, acs_core.v on asic-gf180-k7-opt) and
  * [[SaturatingAcs]] (legacy, asic-gf180-k7-3x4).
  */
trait AcsArithmetic {
  /** pm + bm in the metric number system. */
  def add(p: ViterbiParams, pm: UInt, bm: UInt): UInt
  /** True when metric a is strictly better (smaller) than b. */
  def better(p: ViterbiParams, a: UInt, b: UInt): Bool
  /** Metric of every state but 0 before the first trellis step. */
  def initOther(p: ViterbiParams): UInt
  /** Whether the core's MSB renormalization applies to this arithmetic. */
  def supportsNormalization: Boolean
  /** true: the argmin starts from an all-ones best metric and takes
    * `pm <= best` (unsigned). false: it starts from a "no candidate yet"
    * flag and takes `!better(best, pm)`. Both break ties toward the later state. */
  def orderedArgmin: Boolean
  /** Whether metric width `w` is safe for this code (see each implementation). */
  def metricWidthOk(p: ViterbiParams, w: Int): Boolean
  /** The rule behind [[metricWidthOk]], for error messages. */
  def metricWidthRule: String
  /** Smallest safe metric width; ViterbiParams requires metricWidth >= this. */
  def minMetricWidth(p: ViterbiParams): Int =
    Iterator.from(math.max(2, p.bmWidth)).find(metricWidthOk(p, _)).get
  def suffix: String = ""
}

/** acs_core.v: unsigned add that saturates at 2^Wm-1, plain unsigned compare.
  *
  * Width rule, with B the largest branch metric (n for hard decision) and
  * M = K-1: live metrics span at most M*B, and one ACS adds at most B.
  *  - normalize = true: renormalization only fires once the best metric
  *    reaches 2^(Wm-1), so the largest metric is at most
  *    2^(Wm-1) - 1 + M*B + B, which must not saturate: (M+1)*B <= 2^(Wm-1).
  *  - normalize = false: metrics grow until they saturate, so this is for
  *    bounded frames only; the width must at least hold one full spread plus
  *    an add: (M+1)*B < 2^Wm.
  */
case object SaturatingAcs extends AcsArithmetic {
  def add(p: ViterbiParams, pm: UInt, bm: UInt): UInt = {
    val w   = p.pmWidth
    val sum = pm.pad(w) +& bm.pad(w)
    Mux(sum(w), Fill(w, 1.U(1.W)), sum(w - 1, 0))
  }
  def better(p: ViterbiParams, a: UInt, b: UInt): Bool = a < b
  def initOther(p: ViterbiParams): UInt = ((BigInt(1) << p.pmWidth) - 1).U(p.pmWidth.W)
  def supportsNormalization = true
  def orderedArgmin = true
  def metricWidthOk(p: ViterbiParams, w: Int): Boolean = {
    val need = BigInt(p.m + 1) * p.maxBranchMetric
    if (p.normalize) need <= (BigInt(1) << (w - 1)) else need < (BigInt(1) << w)
  }
  def metricWidthRule =
    "saturating: K*Bmax <= 2^(Wm-1) with normalize, K*Bmax < 2^Wm without"
}

/** acs_core.v (asic-gf180-k7-opt): wrapping Wm-bit metrics, never normalized
  * or saturated. ViterbiParams picks the smallest safe Wm by default.
  *
  * Metrics wrap freely; a is better than b when (a - b) mod 2^W is
  * negative, which is exact while the spread of live metrics stays below
  * 2^(W-1). No renormalization is needed.
  *
  * Width rule (shared with the Verilog): the unseeded states start at the
  * offset 2^(Wm-2), which must exceed the largest true-path spread M*B
  * (M = K-1, B = largest branch metric, n for hard decision), and
  * offset + M*B must stay below 2^(Wm-1); both hold iff 2^(Wm-2) > M*B.
  * 6 bits cover K=7 rate 1/2 hard decision (16 > 12).
  *
  * ACS ties go to p0 (surv = sign of m1 - m0); the argmin uses a valid flag
  * and the same modulo compare, ties toward the later state.
  */
case object ModuloAcs extends AcsArithmetic {
  def add(p: ViterbiParams, pm: UInt, bm: UInt): UInt = (pm +% bm.pad(p.pmWidth))(p.pmWidth - 1, 0)
  def better(p: ViterbiParams, a: UInt, b: UInt): Bool = (a - b)(p.pmWidth - 1)
  def initOther(p: ViterbiParams): UInt = (BigInt(1) << (p.pmWidth - 2)).U(p.pmWidth.W)
  def supportsNormalization = false
  def orderedArgmin = false
  def metricWidthOk(p: ViterbiParams, w: Int): Boolean =
    w >= 3 && (BigInt(1) << (w - 2)) > BigInt(p.m) * p.maxBranchMetric
  def metricWidthRule = "modulo: 2^(Wm-2) > (K-1)*Bmax"
  override def suffix: String = "_mod"
}

/** One radix-2 add-compare-select (acs_core.v). Ties go to predecessor p0. */
class AcsUnit(p: ViterbiParams) extends Module {
  override def desiredName = s"AcsUnit_${p.name}"
  val io = IO(new Bundle {
    val pm0  = Input(UInt(p.pmWidth.W))
    val pm1  = Input(UInt(p.pmWidth.W))
    val bm0  = Input(UInt(p.bmWidth.W))
    val bm1  = Input(UInt(p.bmWidth.W))
    val pm   = Output(UInt(p.pmWidth.W))
    /** 0 = predecessor p0 survives, 1 = p1 */
    val surv = Output(Bool())
  })
  val m0 = p.acs.add(p, io.pm0, io.bm0)
  val m1 = p.acs.add(p, io.pm1, io.bm1)
  io.surv := p.acs.better(p, m1, m0)
  io.pm   := Mux(io.surv, m1, m0)
}
