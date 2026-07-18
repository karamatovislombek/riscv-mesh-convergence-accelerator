# ===========================================================================
# Mesh Convergence Estimation Accelerator -- build & verification driver.
#
#   make luts      regenerate the pow2 LUT include from the model
#   make vectors   regenerate randomized + directed test vectors
#   make fw        assemble firmware and build DMEM images
#   make test      run every unit / engine / system testbench + checkers
#   make perf      measured-throughput run + derived headline numbers
#   make soc       run the demo firmware and the SW baseline on the SoC
#   make lint      verilator --lint-only (skipped cleanly if not installed)
#   make all       vectors + fw + test + perf + soc
#   make clean     remove generated artifacts
#
# Requirements: iverilog (>= 11), python3 with numpy, optionally verilator.
# ===========================================================================

IVERILOG ?= iverilog
VVP      ?= vvp
PYTHON   ?= python3
IFLAGS    = -g2012 -Irtl/lib

RTL_LIB   = rtl/lib/divu_seq.sv rtl/lib/sqrt64_seq.sv rtl/lib/log2_u32.sv \
            rtl/lib/pow2_q16.sv
RTL_ACCEL = rtl/accel/mce_fifo.sv rtl/accel/mce_dma_rd.sv \
            rtl/accel/l2_engine.sv rtl/accel/gci_engine.sv \
            rtl/accel/mce_accel_top.sv
RTL_CORE  = rtl/core/rv32i_core.sv
RTL_SOC   = rtl/soc/soc_top.sv
RTL_ALL   = $(RTL_LIB) $(RTL_ACCEL) $(RTL_CORE) $(RTL_SOC)

SIM       = sim
VEC       = $(SIM)/vectors
PERF_N   ?= 32768

.PHONY: all test perf soc lint clean luts vectors fw dirs \
        test-lib test-l2 test-gci test-accel

all: vectors fw test perf soc

dirs:
	@mkdir -p $(SIM) $(VEC) fw/build

# ---------------------------------------------------------------- generation
luts: dirs
	$(PYTHON) tools/gen_luts.py
	@echo "LUT include regenerated."

vectors: dirs
	$(PYTHON) tools/gen_vectors.py

fw: dirs
	$(PYTHON) tools/rvasm.py --selftest
	$(PYTHON) tools/mk_fw_images.py

# ------------------------------------------------------------------ unit libs
test-lib: dirs
	$(IVERILOG) $(IFLAGS) -o $(SIM)/tb_lib.vvp $(RTL_LIB) tb/tb_lib_units.sv
	$(VVP) $(SIM)/tb_lib.vvp | tee $(SIM)/lib.log
	$(PYTHON) tools/check_lib.py

test-l2: dirs vectors
	$(IVERILOG) $(IFLAGS) -o $(SIM)/tb_l2.vvp \
	    rtl/lib/divu_seq.sv rtl/lib/sqrt64_seq.sv \
	    rtl/accel/l2_engine.sv tb/tb_l2_engine.sv
	$(VVP) $(SIM)/tb_l2.vvp | tee $(SIM)/l2.log

test-gci: dirs vectors
	$(IVERILOG) $(IFLAGS) -o $(SIM)/tb_gci.vvp $(RTL_LIB) \
	    rtl/accel/gci_engine.sv tb/tb_gci_engine.sv
	$(VVP) $(SIM)/tb_gci.vvp | tee $(SIM)/gci.log

test-accel: dirs vectors
	$(IVERILOG) $(IFLAGS) -o $(SIM)/tb_accel.vvp \
	    $(RTL_LIB) $(RTL_ACCEL) tb/tb_accel_top.sv
	$(VVP) $(SIM)/tb_accel.vvp | tee $(SIM)/accel.log

# full functional suite + cross-checks against the double-precision model
test: test-lib test-l2 test-gci test-accel
	$(PYTHON) tools/check_results.py
	@echo
	@echo "All functional tests passed."

# ------------------------------------------------------------------ perf/SoC
perf: dirs vectors
	$(IVERILOG) $(IFLAGS) -o $(SIM)/tb_perf.vvp \
	    $(RTL_LIB) $(RTL_ACCEL) tb/tb_perf.sv
	$(VVP) $(SIM)/tb_perf.vvp +N=$(PERF_N)
	$(PYTHON) tools/check_perf.py

soc: dirs fw
	$(IVERILOG) $(IFLAGS) -o $(SIM)/tb_soc.vvp \
	    $(RTL_LIB) $(RTL_ACCEL) $(RTL_CORE) $(RTL_SOC) tb/tb_soc.sv
	@echo "--- demo self-check firmware ---"
	$(VVP) $(SIM)/tb_soc.vvp +NAME=demo +EXPECT=600D0000 \
	    +IMEM=fw/build/demo_imem.hex +DMEM=fw/build/demo_dmem.hex \
	    2>/dev/null
	@echo "--- software L2 baseline ---"
	$(VVP) $(SIM)/tb_soc.vvp +NAME=sw_baseline \
	    +IMEM=fw/build/sw_imem.hex +DMEM=fw/build/sw_dmem.hex 2>/dev/null

lint:
	@if command -v verilator >/dev/null 2>&1; then \
	    echo "verilator lint..."; \
	    verilator --lint-only -Wall -Irtl/lib $(RTL_ALL) \
	        --top-module soc_top || true; \
	else \
	    echo "verilator not found -- skipping lint (optional)."; \
	fi

clean:
	rm -rf $(SIM)/*.vvp $(SIM)/*.vcd $(SIM)/*.log \
	       $(SIM)/*.txt $(VEC)/*.txt $(VEC)/*.hex \
	       fw/build/*.hex fw/build/*.txt \
	       $(SIM)/__pycache__ tools/__pycache__ model/__pycache__
	@echo "cleaned."
