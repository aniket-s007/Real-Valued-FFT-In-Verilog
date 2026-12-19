# Usage (run from this pynq/ folder, in PowerShell):
#   make sim        -> simulate the AXI-Lite wrapper in xsim, then compare
#                      the raw results against the python fixed-point model
#   make bitstream  -> run Vivado in batch: block design -> .bit + .hwh,
#                      copied into deploy/ (takes several minutes)
#   make clean      -> remove log/ (sim) and build/ (Vivado project)
#
# Vivado must be on PATH, or give its bin folder here or in the environment,
# e.g. make sim VIVADO_BIN=C:/Xilinx/Vivado/2025.1/bin
VIVADO_BIN ?=
ifneq ($(strip $(VIVADO_BIN)),)
export PATH := $(VIVADO_BIN);$(PATH)
endif

BUILD_DIR := log
CORE      := ../../rtl/real_bf.v ../../rtl/rotator.v ../../rtl/switch1.v ../../rtl/stage1.v ../../rtl/stage2.v ../../rtl/stage3.v ../../rtl/stage4.v ../../rtl/top_stage1_stage2.v ../../rtl/top_stage1_stage2_stage3.v ../../rtl/top_stage1_stage2_stage3_stage4.v
SOURCES   := $(CORE) ../../axi/rfft16_axil.v ../tb/tb_rfft16_axil.v
TOP       := tb_rfft16_axil
SNAP      := $(TOP)_sim

.PHONY: all sim compile elaborate simulate check bitstream clean

all: sim

sim: simulate check

compile:
	-mkdir $(BUILD_DIR)
	cd $(BUILD_DIR) && xvlog $(SOURCES)

elaborate: compile
	cd $(BUILD_DIR) && xelab $(TOP) -s $(SNAP) -debug typical

simulate: elaborate
	cd $(BUILD_DIR) && xsim $(SNAP) -R

check:
	python scripts/check_sim_frames.py

bitstream:
	-mkdir build
	cd build && vivado -mode batch -nojournal -log vivado.log -source ../scripts/build_bitstream.tcl

clean:
	-rmdir /s /q $(BUILD_DIR)
	-rmdir /s /q build
