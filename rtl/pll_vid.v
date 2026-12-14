// SPDX-License-Identifier: GPL-3.0-or-later
// Skink Max: the beam's clock, VGA's 25.175 MHz, from the board's 50 MHz.
// A PLL of its own: the main one's clocks all come from a 700 MHz VCO,
// which nothing near 25.175 divides. Fractional, as MiSTer's pll_hdmi is.

`timescale 1ns/10ps
module pll_vid
(
	input  wire refclk,
	input  wire rst,
	output wire outclk_0,
	output wire locked
);

altera_pll #(
	.fractional_vco_multiplier("true"),
	.reference_clock_frequency("50.0 MHz"),
	.pll_fractional_cout(32),
	.pll_dsm_out_sel("1st_order"),
	.operation_mode("direct"),
	.number_of_clocks(1),
	.output_clock_frequency0("25.175000 MHz"),
	.phase_shift0("0 ps"),
	.duty_cycle0(50),
	.pll_type("General"),
	.pll_subtype("General")
) altera_pll_i (
	.rst      (rst),
	.outclk   (outclk_0),
	.locked   (locked),
	.fboutclk (),
	.fbclk    (1'b0),
	.refclk   (refclk)
);

endmodule
