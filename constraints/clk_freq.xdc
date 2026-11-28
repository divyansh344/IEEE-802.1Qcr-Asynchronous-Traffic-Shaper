# clk_freq.xdc
# Only for synthesizing ats_top on its own (out-of-context / quick utilization
# and timing check). 100 MHz = pl_clk0 of the Zynq UltraScale+ PS.
# In the block-design flow this file is NOT needed: the PS IP constrains pl_clk0.
create_clock -period 10.000 -name clk -waveform {0.000 5.000} [get_ports clk]
