package viterbi

import chisel3._
import chisel3.util._

/** Path-metric arithmetic hook. The core only uses metrics through these
  * functions, so a different number system (modulo metrics) swaps in here.
  */
trait AcsArithmetic {
  /** pm + bm in the metric number system. */
  def add(p: ViterbiParams, pm: UInt, bm: UInt): UInt
  /** True when metric a is strictly better (smaller) than b. */
  def better(p: ViterbiParams, a: UInt, b: UInt): Bool
  /** Value seeded into every state but 0 at the start of a stream. */
  def infinity(p: ViterbiParams): UInt
  /** Whether the core's MSB renormalization applies to this arithmetic. */
  def supportsNormalization: Boolean
  /** Whether the core's argmin (seeded with infinity, `<=` toward later
    * states) is valid for this arithmetic. */
  def supportsArgmin: Boolean = true
  def suffix: String = ""
}

/** acs_core.v: unsigned add that saturates at 2^Wm-1, plain unsigned compare. */
case object SaturatingAcs extends AcsArithmetic {
  def add(p: ViterbiParams, pm: UInt, bm: UInt): UInt = {
    val w   = p.metricWidth
    val sum = pm.pad(w) +& bm.pad(w)
    Mux(sum(w), Fill(w, 1.U(1.W)), sum(w - 1, 0))
  }
  def better(p: ViterbiParams, a: UInt, b: UInt): Bool = a < b
  def infinity(p: ViterbiParams): UInt = ((BigInt(1) << p.metricWidth) - 1).U(p.metricWidth.W)
  def supportsNormalization = true
}

/** Planned: two's-complement (modulo) metrics, e.g. ViterbiParams(metricWidth = 6, acs = ModuloAcs).
  *
  * Metrics wrap freely; a is better than b when (a - b) mod 2^W is
  * negative, which is exact while the spread of live metrics stays below
  * 2^(W-1) (spread <= (K-1) * max branch metric for a rate-1/n code, so 6
  * bits cover K=7 hard decision). No renormalization is needed.
  *
  * add/better are written out, but the core still assumes an ordered
  * argmin seeded with `infinity` and a large initial value for the unseeded
  * states, so elaboration stops at the require in ViterbiCore.
  * TODO(modulo): seed non-zero states with 2^(W-2) rather than "infinity",
  *   replace the argmin's best_metric reset with a first-valid flag and use
  *   `better` for its compare, and drop the NORM path when this is selected.
  */
case object ModuloAcs extends AcsArithmetic {
  def add(p: ViterbiParams, pm: UInt, bm: UInt): UInt = (pm +% bm.pad(p.metricWidth))(p.metricWidth - 1, 0)
  def better(p: ViterbiParams, a: UInt, b: UInt): Bool = (a - b)(p.metricWidth - 1)
  def infinity(p: ViterbiParams): UInt = (1 << (p.metricWidth - 2)).U(p.metricWidth.W)
  def supportsNormalization = false
  override def supportsArgmin = false
  override def suffix: String = "_mod"
}

/** One radix-2 add-compare-select (acs_core.v). Ties go to predecessor p0. */
class AcsUnit(p: ViterbiParams) extends Module {
  override def desiredName = s"AcsUnit_${p.name}"
  val io = IO(new Bundle {
    val pm0  = Input(UInt(p.metricWidth.W))
    val pm1  = Input(UInt(p.metricWidth.W))
    val bm0  = Input(UInt(p.bmWidth.W))
    val bm1  = Input(UInt(p.bmWidth.W))
    val pm   = Output(UInt(p.metricWidth.W))
    /** 0 = predecessor p0 survives, 1 = p1 */
    val surv = Output(Bool())
  })
  val m0 = p.acs.add(p, io.pm0, io.bm0)
  val m1 = p.acs.add(p, io.pm1, io.bm1)
  io.surv := p.acs.better(p, m1, m0)
  io.pm   := Mux(io.surv, m1, m0)
}
