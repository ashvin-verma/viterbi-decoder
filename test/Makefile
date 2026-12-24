# Makefile
# See https://docs.cocotb.org/en/stable/quickstart.html for more info
#
#   make                         RTL, second chip (tt_um_ashvin_viterbi2, src/project_v2.v)
#   make TOP=v1                  RTL, first chip (tt_um_ashvin_viterbi, src/project.v; the FPGA builds use it)
#   make CELLS=gf180|sky130      second chip RTL as the ASIC flow builds it: library cells for the storage
#                                (VITERBI_GF180 / VITERBI_SKY130), with behavioral models of those cells,
#                                or the PDK's own models with CELL_MODELS=pdk (needs PDK_ROOT)
#   make CELLS=latch             the same with the generic latch model (VITERBI_LATCH), no cells
#   make GATES=yes PDK=...       gate level, gate_level_netlist.v (what the Tiny Tapeout gl_test job runs,
#                                with PDK and PDK_ROOT in the environment); a subset of the tests, see GL_TEST
#                                in the test modules
#   make WAVES=1 ...             also write sim_build/<build>/tb.fst
#   make COCOTB_TEST_FILTER=regex ...   only the tests whose name matches

# defaults
SIM ?= icarus
WAVES ?= 0
TOPLEVEL_LANG ?= verilog
SRC_DIR = $(PWD)/../src
TOP ?= v2

ifeq ($(TOP),v1)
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
COMPILE_ARGS += -DTOP_V1
else ifeq ($(TOP),v2)
# as in info.yaml
PROJECT_SOURCES = project_v2.v \
	viterbi_core_ip.v \
	vit_tech.v \
	pm_mem.v \
	acs_bfly.v \
	surv_array.v \
	surv_unit.v \
	vit_depunc.v \
	vit_bist.v \
	rs_par_mem.v \
	sym_unpacker_4x.v \
	bit_packer_8x.v \
	ccsds_tx.v
else
$(error TOP must be v1 or v2, not "$(TOP)")
endif

# The test modules read these.
export TOP GATES CELLS ICG

# PDK selection for gate-level sims (set PDK=ihp-sg13g2, PDK=gf180mcuD or PDK=sky130A)

ifneq ($(GATES),yes)

# RTL simulation:
SIM_BUILD		= sim_build/rtl_$(TOP)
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
VERILOG_SOURCES += $(SIM_BUILD)/gf180_cells.v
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

ifneq ($(GATES),yes)
ifeq ($(TOP),v2)

# CELLS: the second chip's storage as the ASIC builds it (src/vit_tech.v).
ifneq ($(CELLS),)
SIM_BUILD = sim_build/cells_$(CELLS)$(if $(filter pdk,$(CELL_MODELS)),_pdk)
ifeq ($(CELLS),gf180)
COMPILE_ARGS += -DVITERBI_GF180
ifeq ($(CELL_MODELS),pdk)
COMPILE_ARGS    += -DFUNCTIONAL
VERILOG_SOURCES += $(PDK_ROOT)/gf180mcuD/libs.ref/gf180mcu_fd_sc_mcu7t5v0/verilog/primitives.v
VERILOG_SOURCES += $(SIM_BUILD)/gf180_cells.v
else
VERILOG_SOURCES += $(PWD)/gf180_gate_model.v
endif
else ifeq ($(CELLS),sky130)
COMPILE_ARGS += -DVITERBI_SKY130
ifeq ($(CELL_MODELS),pdk)
COMPILE_ARGS    += -DFUNCTIONAL -DUNIT_DELAY=\#1
VERILOG_SOURCES += $(PDK_ROOT)/sky130A/libs.ref/sky130_fd_sc_hd/verilog/primitives.v
VERILOG_SOURCES += $(PDK_ROOT)/sky130A/libs.ref/sky130_fd_sc_hd/verilog/sky130_fd_sc_hd.v
else
VERILOG_SOURCES += $(PWD)/ip/sky130_cell_model.v
endif
else ifeq ($(CELLS),latch)
COMPILE_ARGS += -DVITERBI_LATCH
else
$(error CELLS must be gf180, sky130 or latch, not "$(CELLS)")
endif
endif

else

# First chip only.
# ICG=1: simulate the RTL as the ASIC builds it: pm_shift with clock gates
# (VITERBI_ICG), using behavioral models of the GF180 cells it instantiates.
# SURV picks the survivor bit cell: mux (VITERBI_MUXLATCH, what config.json
# builds), latq (plain latches) or sr (VITERBI_SRLATCH).
SURV ?= mux
ifeq ($(ICG),1)
SIM_BUILD = sim_build/rtl_v1_icg_$(SURV)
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
COMPILE_ARGS += -DTB_K_VAL=7 -DTB_D_VAL=32 -DTB_G0_VAL=79 -DTB_G1_VAL=109
SIM_BUILD = sim_build/rtl_k7
endif
endif

endif
endif

# Include the testbench sources:
VERILOG_SOURCES += $(PWD)/tb.v
TOPLEVEL = tb

# List test modules to run, separated by commas and without the .py suffix:
ifeq ($(TOP),v1)
COCOTB_TEST_MODULES = test,test_ccsds
else
COCOTB_TEST_MODULES = test,test_ccsds,test_v2
endif

# include cocotb's make rules to take care of the simulator setup
include $(shell cocotb-config --makefiles)/Makefile.sim

# The PDK's GF180 cells with one change: 10 ps of inertial delay on the mux2.
# The storage bits are mux2 cells with their output fed back, and the PDK's
# functional models have no delay at all: a zero-width pulse on a select, which
# an asynchronous reset can make, would run round the loop for ever and hang
# the simulation (see gf180_gate_model.v). If the text to change is not there,
# the file is used as it is.
$(SIM_BUILD)/gf180_cells.v: $(PDK_ROOT)/gf180mcuD/libs.ref/gf180mcu_fd_sc_mcu7t5v0/verilog/gf180mcu_fd_sc_mcu7t5v0.v | $(SIM_BUILD)
	sed '/^module gf180mcu_fd_sc_mcu7t5v0__mux2_func/,/^endmodule/ s/^\([[:space:]]*or\)[[:space:]]\{1,\}\(MGM_BG_[0-9]*[[:space:]]*([[:space:]]*Z,\)/\1 #0.01 \2/' $< > $@
	@grep -q '#0.01 MGM_BG' $@ || echo "WARNING: no mux2_func output gate found in $<: mux2 cells simulated without delay"
