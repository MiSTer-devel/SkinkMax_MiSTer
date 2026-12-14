# SPDX-License-Identifier: GPL-3.0-or-later
derive_pll_clocks
derive_clock_uncertainty

# core specific constraints
# The PLL's clocks never time against each other, but for clk_sys and
# clk_sd: every crossing goes through a synchroniser or a Gray-coded FIFO
# (rtl/skinkmax_cdc.sv; hps_io's video_calc and sys_top's pll_hdmi_adj in
# MiSTer's framework). clk_sd is twice clk_sys, its edges in step, and the
# card's SPI controller (rtl/skinkmax_spi.sv) crosses between the two as
# one clock's paths, so they're one group and timed against each other.
#   general[0]  clk_sys, 70 MHz: the CPU, the DDR3 port
#   general[1]  25 MHz, unused: the beam's clock before pll_vid
#   general[2]  clk_mem, 116.67 MHz: the SDRAM, with the chip's clock
#   general[3]  clk_opl, 12.727 MHz: the OPL3 (rtl/skinkmax_opl3.sv)
#   general[4]  clk_sd, 140 MHz: the card's SPI shifter
# and pll_vid's one, clk_vid, 25.175 MHz: VGA's pixels (rtl/pll_vid.v).
create_generated_clock -name sdram_pin_clk -invert \
    -source [get_pins {emu|pll|pll_inst|altera_pll_i|general[2].gpll~PLL_OUTPUT_COUNTER|divclk}] \
    [get_ports {SDRAM_CLK}]

set_clock_groups -asynchronous \
    -group [get_clocks {*|pll|pll_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk \
                        *|pll|pll_inst|altera_pll_i|general[4].gpll~PLL_OUTPUT_COUNTER|divclk}] \
    -group [get_clocks {*|pll|pll_inst|altera_pll_i|general[1].gpll~PLL_OUTPUT_COUNTER|divclk}] \
    -group [get_clocks {*|pll_vid|altera_pll_i|*|divclk}] \
    -group [get_clocks {*|pll|pll_inst|altera_pll_i|general[2].gpll~PLL_OUTPUT_COUNTER|divclk \
                        sdram_pin_clk}] \
    -group [get_clocks {*|pll|pll_inst|altera_pll_i|general[3].gpll~PLL_OUTPUT_COUNTER|divclk}]

# pll_vid's clock against the framework's: sys_top.sdc parts the core's
# clocks from its own by the main PLL's name alone, which this one's
# doesn't match. Its crossings, CLK_VIDEO into the scaler and the rest, are
# the framework's, as the main PLL's clk_vid's were.
set_clock_groups -exclusive \
    -group [get_clocks {*|pll_vid|altera_pll_i|*|divclk}] \
    -group [get_clocks {pll_hdmi|pll_hdmi_inst|altera_pll_i|*[0].*|divclk}] \
    -group [get_clocks {pll_audio|pll_audio_inst|altera_pll_i|*[0].*|divclk}] \
    -group [get_clocks {spi_sck}] \
    -group [get_clocks {hdmi_sck}] \
    -group [get_clocks {*|h2f_user0_clk}] \
    -group [get_clocks {FPGA_CLK1_50}] \
    -group [get_clocks {FPGA_CLK2_50}] \
    -group [get_clocks {FPGA_CLK3_50}]

# The SDRAM (rtl/skinkmax_sdram.sv): Alliance's AS4C32M16SB, -7, its
# datasheet's (Rev 1.2, March 2020) Table 16, CAS latency 3, as Skink 2's
# x16.sdc has it. The chip's clock is clk_mem inverted, through a DDIO
# register to the SDRAM_CLK pin. The board's traces are not in these.
set sdram_pins [get_ports {SDRAM_A[*] SDRAM_BA[*] SDRAM_DQ[*] SDRAM_DQML SDRAM_DQMH \
                           SDRAM_nCS SDRAM_nWE SDRAM_nRAS SDRAM_nCAS}]
set_output_delay -clock sdram_pin_clk -max  1.5 $sdram_pins       ;# tIS
set_output_delay -clock sdram_pin_clk -min -0.8 $sdram_pins       ;# tIH
set_input_delay  -clock sdram_pin_clk -max  6.0 [get_ports {SDRAM_DQ[*]}]   ;# tAC
set_input_delay  -clock sdram_pin_clk -min  2.5 [get_ports {SDRAM_DQ[*]}]   ;# tOH
# A READ on edge k: the chip takes it half an edge later (k+0.5), and its
# word is out tAC after the chip's edge two after that (k+2.5), held tOH
# after the next (k+3.5); taken on our edge k+4 (the controller's CAP, 4).
# The default hold, the next word against edge k+4, is the true one: a
# READ an edge, the words come an edge apart.
set_multicycle_path -from [get_clocks sdram_pin_clk] \
    -to [get_clocks {*|pll|pll_inst|altera_pll_i|general[2].gpll~PLL_OUTPUT_COUNTER|divclk}] -setup -end 2

# The card's SPI controller's frame (rtl/skinkmax_spi.sv): clk's side sets
# fr_* and toggles go on one edge; the shifter reads fr_* only once it sees
# go toggled, a clk_sd clock later, and while it's pending fr_* stay put
# (busy). The shifter never takes fr_* on the edge they change, so their
# hold is checked a clk_sd clock earlier; setup is still the next edge's.
# The fitter once put fr_byte[3] by sh[3] and missed the default hold by
# 0.25 ns.
set_multicycle_path -hold -end 1 \
    -from [get_registers {*|skinkmax_spi:spi|fr_byte[*] *|skinkmax_spi:spi|fr_half[*]
                          *|skinkmax_spi:spi|fr_pha *|skinkmax_spi:spi|fr_pol
                          *|skinkmax_spi:spi|fr_endian}] \
    -to [get_clocks {*|pll|pll_inst|altera_pll_i|general[4].gpll~PLL_OUTPUT_COUNTER|divclk}]

# Read data's first hop in the fabric, the pins' input registers (dq_r,
# spread along the chip's top and bottom edges) to dq_f: the fitter alone
# is told it has 7 ns rather than the clock's 8.57, so it places dq_f
# toward the pins. Left to itself it put dq_f by fb_data and rsp_data,
# 4.4 ns spare on that hop and none on this one (-0.005 ns on dq_f[11]).
# Timing analysis uses the clock's own figure.
if {$::quartus(nameofexecutable) == "quartus_fit"} {
    set_max_delay -from [get_registers {*|skinkmax_sdram:sdram|dq_r[*]}] \
                  -to   [get_registers {*|skinkmax_sdram:sdram|dq_f[*]}] 7.0
}
