# 50 MHz target (the MU50 core clock); the Fmax summary in the timing report gives the headroom
create_clock -name clk -period 20.000 [get_ports {clk CLK}]
derive_clock_uncertainty
