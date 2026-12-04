# cocotb system sim for the FPGA frame buffer + transmit engine + trellis
# capture + BER tester
# Usage (WSL): make SIM=icarus                       K=7 as the web demo builds it
#              TB_K=3 make SIM=icarus                (also 5, 9)
#              TB_VARIANT=chip make SIM=icarus       K, D and generators from src/project.v,
#                                                    no debug taps, BER lanes as the chip's core
#              TB_LANES=16 ... make                  BER lanes (default 2)
SIM ?= icarus
TOPLEVEL_LANG = verilog
TB_K ?= 7
TB_VARIANT ?= demo
TB_LANES ?= 2
export TB_K
export TB_VARIANT
export TB_LANES

ROOT = ../../..
RTL  = $(ROOT)/src
FSRC = ../src

VERILOG_SOURCES = $(RTL)/project.v $(RTL)/viterbi_core.v $(RTL)/acs_core.v \
  $(RTL)/branch_metric.v $(RTL)/expected_bits.v $(RTL)/pm_bank.v \
  $(RTL)/survivor_mem.v $(RTL)/pm_shift.v $(RTL)/survivor_latch.v $(RTL)/traceback_v2.v $(RTL)/sym_unpacker_4x.v \
  $(RTL)/sym_unpacker_2x3.v $(RTL)/bit_packer_8x.v $(RTL)/ham2.v $(RTL)/ham3.v \
  $(RTL)/ccsds_tx.v \
  $(FSRC)/viterbi_axi_framebuf.v $(FSRC)/fb_tx_engine.v $(FSRC)/ber_tester.v tb_fb_system.v

# K=7 generators: CCSDS 171/133 as masks on {state, new_bit}, new bit in the
# LSB (octal 117/155 = 79/109), the chip's defaults since 3afd32b.
ifeq ($(TB_VARIANT),chip)
  KP  = $(shell python3 ../scripts/chip_params.py --make) \
        -Ptb_fb_system.BER_WM=4 -Ptb_fb_system.BER_TXPAR=1 -Ptb_fb_system.VARIANT=1
  DBG =
  SIM_BUILD = sim_build_chip_l$(TB_LANES)
else
  DBG = -DVITERBI_DBG
  SIM_BUILD = sim_build_k$(TB_K)_l$(TB_LANES)
  ifeq ($(TB_K),3)
    KP = -Ptb_fb_system.K=3 -Ptb_fb_system.D=12 -Ptb_fb_system.G0=7 -Ptb_fb_system.G1=5
  else ifeq ($(TB_K),5)
    KP = -Ptb_fb_system.K=5 -Ptb_fb_system.D=24 -Ptb_fb_system.G0=19 -Ptb_fb_system.G1=29
  else ifeq ($(TB_K),9)
    KP = -Ptb_fb_system.K=9 -Ptb_fb_system.D=60 -Ptb_fb_system.G0=369 -Ptb_fb_system.G1=491
  else
    KP = -Ptb_fb_system.K=7 -Ptb_fb_system.D=42 -Ptb_fb_system.G0=79 -Ptb_fb_system.G1=109
  endif
endif

COMPILE_ARGS += -g2012 $(DBG) $(KP) -Ptb_fb_system.LANES=$(TB_LANES)
COCOTB_TOPLEVEL = tb_fb_system
# test_fb_system: decode + trellis capture + BER registers (web-demo builds)
# test_txrx:      transmit engine, loopback, mode switching, register map
COCOTB_TEST_MODULES ?= test_fb_system,test_txrx

include $(shell cocotb-config --makefiles)/Makefile.sim
