IVERILOG ?= iverilog
VVP      ?= vvp
PYTHON   ?= python3

CORE_RTL  = rtl/ats_timer.v rtl/ats_ingress.v rtl/ats_scheduler.v \
            rtl/ats_sync_fifo.v rtl/ats_tx_select.v rtl/ats_top.v
AXI_RTL   = $(CORE_RTL) rtl/ats_axi.v
BEHAV_RTL = behavioral_model/rtl/ats_timer.v behavioral_model/rtl/ats_ingress.v \
            behavioral_model/rtl/ats_scheduler.v behavioral_model/rtl/ats_sync_fifo.v \
            behavioral_model/rtl/ats_tx_select.v behavioral_model/rtl/ats_top.v

MOCK_OUT ?= /tmp/ats_mock_out

.PHONY: all sim_core sim_axi sim_behav test_sw plots clean

all: sim_core sim_axi sim_behav test_sw

sim_core:
	$(IVERILOG) -g2005 -o build_core.vvp $(CORE_RTL) sim/tb_ats_top.v
	$(VVP) build_core.vvp > build_core.log
	cat build_core.log
	grep -q "ALL CHECKS PASSED" build_core.log

sim_axi:
	$(IVERILOG) -g2005 -o build_axi.vvp $(AXI_RTL) sim/tb_ats_axi.v
	$(VVP) build_axi.vvp > build_axi.log
	cat build_axi.log
	grep -q "ALL WRAPPER CHECKS PASSED" build_axi.log

sim_behav:
	$(IVERILOG) -g2005 -o build_behav.vvp $(BEHAV_RTL) behavioral_model/sim/tb_ats_top.v
	$(VVP) build_behav.vvp > build_behav.log
	cat build_behav.log
	grep -q "ALL 22 CHECKS PASSED" build_behav.log

test_sw:
	$(PYTHON) sw/test_offline.py $(MOCK_OUT)

plots:
	$(PYTHON) sw/plot_results.py results docs/figures

clean:
	rm -f build_core.vvp build_axi.vvp build_behav.vvp build_core.log build_axi.log build_behav.log *.vvp *.vcd ats_results.csv
	rm -rf $(MOCK_OUT) results_mock
