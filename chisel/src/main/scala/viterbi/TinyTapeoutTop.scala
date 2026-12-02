package viterbi

import chisel3._
import chisel3.util._

/** sym_unpacker_4x.v / sym_unpacker_2x3.v: one byte in, floor(8/width)
  * symbols out, symbol 0 in the low bits, unused high bits ignored.
  * Synchronous reset. Widths other than 2 and 3 have no Verilog counterpart. */
class SymUnpacker(symWidth: Int, tag: String) extends Module {
  override def desiredName = s"SymUnpacker_${tag}"
  require(symWidth >= 1 && symWidth <= 8, "symbols must fit in a byte")
  private val n = 8 / symWidth
  val io = IO(new Bundle {
    val in  = Flipped(Decoupled(UInt(8.W)))
    val out = Decoupled(UInt(symWidth.W))
  })
  val inReady  = RegInit(true.B)
  val outValid = RegInit(false.B)
  val sym      = RegInit(0.U(symWidth.W))
  val byteBuf  = RegInit(0.U(8.W))
  val symCount = RegInit(0.U(math.max(1, log2Ceil(n)).W))
  val hasData  = RegInit(false.B)

  val syms = VecInit((0 until n).map(i => byteBuf((i + 1) * symWidth - 1, i * symWidth)))
  when(io.in.valid && inReady) {
    byteBuf  := io.in.bits
    symCount := 0.U
    hasData  := true.B
    inReady  := false.B
    outValid := true.B
    sym      := io.in.bits(symWidth - 1, 0)
  }.elsewhen(outValid && io.out.ready && hasData) {
    when(symCount === (n - 1).U) {
      outValid := false.B
      hasData  := false.B
      inReady  := true.B
    }.otherwise {
      symCount := symCount + 1.U
      if (n > 1) sym := syms(symCount + 1.U)
    }
  }
  io.in.ready  := inReady
  io.out.valid := outValid
  io.out.bits  := sym
}

/** bit_packer_8x.v: packs decoded bits LSB first. Bits are always accepted;
  * an unread byte is overwritten by the next one. Synchronous reset. */
class BitPacker(tag: String) extends Module {
  override def desiredName = s"BitPacker_${tag}"
  val io = IO(new Bundle {
    val in  = Flipped(Valid(Bool()))
    val out = Decoupled(UInt(8.W))
  })
  val shift    = RegInit(0.U(8.W))
  val count    = RegInit(0.U(3.W))
  val outValid = RegInit(false.B)
  val outByte  = RegInit(0.U(8.W))

  when(outValid && io.out.ready) { outValid := false.B }
  when(io.in.valid) {
    val next = Cat(io.in.bits, shift(7, 1))
    shift := next
    count := count + 1.U
    when(count === 7.U) {
      outByte  := next
      outValid := true.B
    }
  }
  io.out.valid := outValid
  io.out.bits  := outByte
}

/** tt_um_ashvin_viterbi (project.v): Tiny Tapeout pin wrapper.
  *
  *  ui_in[7] mode: 0 = raw symbols, 1 = byte batch
  *  Mode 0: ui_in[0] valid, ui_in[RATE:1] symbol, uo_out = {0, ready, bit, bit_valid}
  *  Mode 1: uio_in byte, ui_in[0] byte_valid, ui_in[4] read_ack,
  *          ui_in[5] read_en (readEnable = true: uio drives only while it is high),
  *          uo_out = {0, done, busy, ready, byte_out_valid, byte_in_ready}, uio_out byte
  *  ui_in[3] force_state0 in both modes.
  *
  * The port names match project.v; the module name carries the config tag
  * unless `moduleName` is given (the dispatch shim in Emit picks variants).
  */
class TinyTapeoutTop(p: ViterbiParams, moduleName: Option[String] = None, readEnable: Boolean = true)
    extends RawModule {
  require(p.branchMetric == HardHamming, "the TT pinout carries hard-decision symbols only")
  require(p.rate <= 6, s"rate 1/${p.rate}: Mode 0 symbols on ui_in[n:1] must stay below the mode pin ui_in[7]")
  // readEnable = false is the pin behaviour before the Mode 1 silicon fix
  // (uio always driven in Mode 1), used by the legacy variants.
  override def desiredName =
    moduleName.getOrElse(s"tt_um_ashvin_viterbi_${p.name}" + (if (readEnable) "" else "_noren"))

  val ui_in   = IO(Input(UInt(8.W)))
  val uo_out  = IO(Output(UInt(8.W)))
  val uio_in  = IO(Input(UInt(8.W)))
  val uio_out = IO(Output(UInt(8.W)))
  val uio_oe  = IO(Output(UInt(8.W)))
  val ena     = IO(Input(Bool()))
  val clk     = IO(Input(Clock()))
  val rst_n   = IO(Input(Bool()))

  private val rate = p.rate
  val mode = ui_in(7)
  val rstI = !rst_n

  // viterbi_core.v uses an async reset; the unpacker and packer are sync.
  val core = withClockAndReset(clk, rstI.asAsyncReset) { Module(new ViterbiCore(p)) }
  val unp  = withClockAndReset(clk, rstI) { Module(new SymUnpacker(rate, p.name)) }
  val pck  = withClockAndReset(clk, rstI) { Module(new BitPacker(p.name)) }

  unp.io.in.valid  := Mux(mode, ui_in(0), false.B)
  unp.io.in.bits   := Mux(mode, uio_in, 0.U)
  unp.io.out.ready := core.io.in.ready
  pck.io.in        := core.io.out
  pck.io.out.ready := Mux(mode, ui_in(4), false.B)

  core.io.in.valid    := Mux(mode, unp.io.out.valid, ui_in(0))
  core.io.in.bits     := Mux(mode, unp.io.out.bits, ui_in(rate, 1))
  core.io.forceState0 := ui_in(3)

  val batchBusy = !unp.io.in.ready || pck.io.out.valid
  val batchDone = pck.io.out.valid

  uo_out := Cat(
    0.U(3.W),
    Mux(mode, batchDone, false.B),
    Mux(mode, batchBusy, false.B),
    core.io.in.ready,
    Mux(mode, pck.io.out.valid, core.io.out.bits),
    Mux(mode, unp.io.in.ready, core.io.out.valid))
  uio_out := Mux(mode, pck.io.out.bits, 0.U)
  // Mode 1 silicon fix: drive uio only while ui_in[5] (read_en) is high.
  val drive = if (readEnable) mode && ui_in(5) else mode
  uio_oe  := Mux(drive, "hff".U(8.W), 0.U)
}
