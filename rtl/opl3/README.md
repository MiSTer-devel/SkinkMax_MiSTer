# OPL3

Greg Taylor's opl3_fpga, a YMF262 in SystemVerilog:
https://github.com/gtaylormb/opl3_fpga, commit
491a4dc9bb25c33e0183caaf683102b9ce273bc1 (21 September 2025). LGPL-3.0 or
later (COPYING.LESSER); afifo.v is Gisselquist Technology's, GPL-3.0.

The files are its `fpga/modules/*/src` and `top_level/pkg`, flattened, less
the I2S and AXI parts. Skink Max's own side is `rtl/skinkmax_opl3.sv`.

Changed here, each marked "Skink Max" in the file:

- `opl3_pkg.sv`: `CLK_FREQ` 12.727272 MHz (the PLL's 700 MHz / 55);
  `DAC_OUTPUT_WIDTH` 16, the chip's own samples; `INSTANTIATE_TIMERS` 1, so
  the status register and IRQ work; `CLK_DIV_COUNT` 256, set by hand.
- `host_if.sv`, `opl3.sv`: the write FIFO's full flag out as `wr_full`.
- `channels.sv`: left is output A only and right is B only, as the chip's
  DOAB output and Nuked-OPL3's `OPL3_Generate`
  (https://github.com/nukeykt/Nuked-OPL3, `opl3.c`); upstream added A+C
  and B+D, so OPL2-mode channels, which go to all four, came out doubled.
  Also `channel_clamped`, out through `opl3.sv`: the clamp cut the sample.
