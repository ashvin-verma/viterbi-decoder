package viterbi

import scala.collection.mutable.ArrayBuffer

/** Scala reference for the generator: convolutional encoder plus a
  * bit-accurate model of the streaming decoder (same metric saturation,
  * renormalization, tie-breaks, warm-up and D-step traceback), so hardware
  * output can be compared bit for bit, with or without channel errors.
  * Hard decision and [[SoftDecision]] branch metrics and both ACS
  * arithmetics ([[ModuloAcs]], [[SaturatingAcs]]) are modelled. Storage
  * choices do not change the decoded bits, so the model ignores them.
  */
object ReferenceModel {

  /** Hard symbols for `bits` followed by K-1 zero tail bits. */
  def encode(p: ViterbiParams, bits: Seq[Int], tail: Boolean = true): Seq[Int] = {
    val mask  = (1 << p.m) - 1
    var state = 0
    val in    = if (tail) bits ++ Seq.fill(p.m)(0) else bits
    in.map { b =>
      val sym = p.expectedSymbol(state, b)
      state = ((state << 1) | (b & 1)) & mask
      sym
    }
  }

  /** Hard symbol -> soft symbol with full confidence (field i = bit i). */
  def toSoft(p: ViterbiParams, bits: Int, hardSym: Int): Int =
    (0 until p.rate).map { i => (if (((hardSym >> i) & 1) == 1) (1 << bits) - 1 else 0) << (i * bits) }.sum

  def branchMetric(p: ViterbiParams, rx: Int, expected: Int): Int = p.branchMetric match {
    case HardHamming => Integer.bitCount((rx ^ expected) & ((1 << p.rate) - 1))
    case SoftDecision(q) =>
      val max = (1 << q) - 1
      (0 until p.rate).map { i =>
        val r = (rx >> (i * q)) & max
        if (((expected >> i) & 1) == 1) max - r else r
      }.sum
    case other => throw new IllegalArgumentException(s"no model for $other")
  }

  /** Streaming decoder model; feed symbols one at a time. */
  class Decoder(p: ViterbiParams) {
    require(p.acs == SaturatingAcs || p.acs == ModuloAcs, s"no model for ${p.acs}")
    private val modulo = p.acs == ModuloAcs
    private val s    = p.numStates
    private val d    = p.tracebackDepth
    private val wm   = p.pmWidth
    private val inf  = (1 << wm) - 1
    private val msb  = 1 << (p.m - 1)
    private val init = if (modulo) 1 << (wm - 2) else inf
    private var pm   = Array.tabulate(s)(i => if (i == 0) 0 else init)
    private var norm = false
    private val rows = Array.fill(d)(new Array[Boolean](s))
    private var wrPtr   = 0
    private var commits = 0L

    private def add(a: Int, b: Int) = if (modulo) (a + b) & inf else math.min(a + b, inf)
    /** a strictly better than b */
    private def lt(a: Int, b: Int)  = if (modulo) ((a - b) & inf) >= (1 << (wm - 1)) else a < b

    /** Returns the decoded bit produced by this symbol's traceback, if any. */
    def step(rx: Int, forceState0: Boolean = false): Option[Int] = {
      val next  = new Array[Int](s)
      val row   = rows(wrPtr)
      var best  = inf
      var bestS = 0
      var bestV = false
      for (j <- 0 until s) {
        val p0  = j >> 1
        val p1  = p0 | msb
        val b   = j & 1
        def rn(x: Int) = if (norm) x & (inf >> 1) else x
        val m0  = add(rn(pm(p0)), branchMetric(p, rx, p.expectedSymbol(p0, b)))
        val m1  = add(rn(pm(p1)), branchMetric(p, rx, p.expectedSymbol(p1, b)))
        val sv  = lt(m1, m0)
        next(j) = if (sv) m1 else m0
        row(j)  = sv
        // ties toward the later state; modulo starts from "no candidate"
        if ((!modulo || bestV) && lt(best, next(j))) ()
        else { best = next(j); bestS = j; bestV = true }
      }
      norm = p.normalize && (best & (1 << (wm - 1))) != 0
      pm = next
      val startTime = wrPtr
      wrPtr = (wrPtr + 1) % d
      commits += 1
      if (commits < d) None
      else {
        var st = if (forceState0) 0 else bestS
        var t  = startTime
        for (_ <- 0 until d - 1) {
          val sv = if (rows(t)(st)) 1 else 0
          st = (sv << (p.m - 1)) | (st >> 1)
          t  = if (t == 0) d - 1 else t - 1
        }
        Some(st & 1)
      }
    }
  }

  def decode(p: ViterbiParams, syms: Seq[Int], forceState0: Boolean = false): Seq[Int] = {
    val dec = new Decoder(p)
    syms.flatMap(dec.step(_, forceState0))
  }
}
