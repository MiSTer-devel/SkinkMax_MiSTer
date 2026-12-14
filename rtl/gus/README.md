# The GF1

`gf1.v` is the Gravis Ultrasound's GF1 chip: nukeykt's GF1 emulator from
[LPC-GUS](https://github.com/nukeykt/LPC-GUS) (Copyright (C) 2024 nukeykt,
GPL-2.0 or later), worked out from John McMaster's decap and die shot of the
chip. It's taken as MiSTer's ao486 core has it
([ao486_MiSTer](https://github.com/MiSTer-devel/ao486_MiSTer)
`rtl/soc/gus/gf1.v`, commit 3f9d509), which gives it a parallel 16-bit
output, a 16-bit memory bus and a CPU-side DMA port. It's unchanged here but
for the header naming where it came from and one output, `RUN`: register
0x4C's bit 0, the chip out of reset: starting it empties
`../skinkmax_gus.sv`'s cache, so the chip sees what the CPU wrote to its
memory meanwhile.

`spram.sv` is ours: the single-port block RAM `gf1.v` instantiates, as ao486's
`rtl/common/bram.vhd` makes it.

`../skinkmax_gus.sv` puts the chip on Skink Max's device bus, makes its
clock, and gives it its memory in the SDRAM (`../skinkmax_sdram.sv`)
through a cache.
