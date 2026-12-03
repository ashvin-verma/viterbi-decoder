# Makefile
# See https://docs.cocotb.org/en/stable/quickstart.html for more info

# defaults
SIM ?= icarus
WAVES ?= 1
TOPLEVEL_LANG ?= verilog
SRC_DIR = $(PWD)/../src
PROJECT_SOURCES = project.v \
	viterbi_core.v \
	branch_metric.v \
	expected_bits.v \
	ham2.v \
	ham3.v \
	acs_core.v \
	pm_shift.v \
	survivor_latch.v \
	traceback_v2.v \
	sym_unpacker_4x.v \
	sym_unpacker_2x3.v \
	bit_packer_8x.v \
	conv_encoder.v \
	ccsds_tx.v

# PDK selection for gate-level sims (set PDK=ihp-sg13g2, PDK=gf180mcuD or PDK=sky130A)

ifneq ($(GATES),yes)

# RTL simulation:
SIM_BUILD		= sim_build/rtl
VERILOG_SOURCES += $(addprefix $(SRC_DIR)/,$(PROJECT_SOURCES))

else

# Gate level simulation:
SIM_BUILD		= sim_build/gl
COMPILE_ARGS    += -DGL_TEST
COMPILE_ARGS    += -DFUNCTIONAL
COMPILE_ARGS    += -DSIM
COMPILE_ARGS    += -DUNIT_DELAY=\#1

ifeq ($(PDK),ihp-sg13g2)
# IHP SG13G2 PDK
COMPILE_ARGS    += -gno-specify
VERILOG_SOURCES += $(PWD)/sg13g2_stdcell_functional.v
else ifeq ($(PDK),gf180mcuD)
# GF180MCU PDK
COMPILE_ARGS    += -DUSE_POWER_PINS
VERILOG_SOURCES += $(PDK_ROOT)/gf180mcuD/libs.ref/gf180mcu_fd_sc_mcu7t5v0/verilog/primitives.v
VERILOG_SOURCES += $(PDK_ROOT)/gf180mcuD/libs.ref/gf180mcu_fd_sc_mcu7t5v0/verilog/gf180mcu_fd_sc_mcu7t5v0.v
else
# Sky130 PDK
COMPILE_ARGS    += -DUSE_POWER_PINS
VERILOG_SOURCES += $(PDK_ROOT)/sky130A/libs.ref/sky130_fd_sc_hd/verilog/primitives.v
VERILOG_SOURCES += $(PDK_ROOT)/sky130A/libs.ref/sky130_fd_sc_hd/verilog/sky130_fd_sc_hd.v
endif

# this gets copied in by the GDS action workflow
VERILOG_SOURCES += $(PWD)/gate_level_netlist.v

endif

# Allow sharing configuration between design and testbench via `include`:
COMPILE_ARGS 		+= -I$(SRC_DIR)
COMPILE_ARGS 		+= -g2012

# ICG=1: simulate the RTL as the ASIC builds it: pm_shift with clock gates
# (VITERBI_ICG), using behavioral models of the GF180 cells it instantiates.
# SURV picks the survivor bit cell: latq (plain latches, what config.json
# builds), mux (VITERBI_MUXLATCH) or sr (VITERBI_SRLATCH).
SURV ?= latq
ifeq ($(ICG),1)
COMPILE_ARGS += -DVITERBI_ICG
ifeq ($(SURV),mux)
COMPILE_ARGS += -DVITERBI_MUXLATCH
else ifeq ($(SURV),sr)
COMPILE_ARGS += -DVITERBI_SRLATCH
endif
VERILOG_SOURCES += $(PWD)/gf180_icg_model.v $(PWD)/gf180_gate_model.v
endif

# Parametric K override: set TB_K=3, TB_K=5, or TB_K=7 to reconfigure the RTL
ifdef TB_K
ifeq ($(TB_K),3)
COMPILE_ARGS += -DTB_K_VAL=3 -DTB_D_VAL=12 -DTB_G0_VAL=7 -DTB_G1_VAL=5
SIM_BUILD = sim_build/rtl_k3
else ifeq ($(TB_K),5)
COMPILE_ARGS += -DTB_K_VAL=5 -DTB_D_VAL=24 -DTB_G0_VAL=19 -DTB_G1_VAL=29
SIM_BUILD = sim_build/rtl_k5
else ifeq ($(TB_K),7)
COMPILE_ARGS += -DTB_K_VAL=7 -DTB_D_VAL=32 -DTB_G0_VAL=121 -DTB_G1_VAL=91
SIM_BUILD = sim_build/rtl_k7
endif
endif

# Include the testbench sources:
VERILOG_SOURCES += $(PWD)/tb.v
TOPLEVEL = tb

# List test modules to run, separated by commas and without the .py suffix:
COCOTB_TEST_MODULES = test,test_ccsds

# include cocotb's make rules to take care of the simulator setup
include $(shell cocotb-config --makefiles)/Makefile.sim
