derive_pll_clocks
derive_clock_uncertainty

# core specific constraints
# clk_sys (the CPU, general[0]) and clk_vid (640x480's pixels, general[1])
# share a PLL but never time against each other: every crossing goes
# through a synchroniser (skinkmax_video's running_s; hps_io's video_calc
# and sys_top's pll_hdmi_adj in MiSTer's framework).
set_clock_groups -asynchronous \
    -group [get_clocks {*|pll|pll_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}] \
    -group [get_clocks {*|pll|pll_inst|altera_pll_i|general[1].gpll~PLL_OUTPUT_COUNTER|divclk}]
