# Skink Max core for MiSTer

Skink Max is a computer that runs on the [MiSTer FPGA](https://github.com/MiSTer-devel/Wiki_MiSTer/wiki):
a 64-bit RISC-V CPU with its own video, sound, card slot and input, running
the stock Linux kernel and [Chimera Linux](https://chimera-linux.org)'s
userland. This repository is its hardware: the MiSTer core.

- **Docs:** <https://bleach86.github.io/skinkmax-os/>
- **Software** (boot loader, card image, hardware tests, docs):
  [skinkmax-os](https://github.com/bleach86/skinkmax-os)
- **Packages:** [skinkmax-cports](https://github.com/bleach86/skinkmax-cports)
  (branch `skinkmax`)

## Using it

Copy the newest `releases/SkinkMax_YYYYMMDD.rbf` to the MiSTer's
`_Computer` folder. From skinkmax-os's newest
[release](https://github.com/bleach86/skinkmax-os/releases/latest), put
`boot1.rom` in `games/SkinkMax` on the MiSTer and write the card image to
an SD card for the I/O board's slot. Then load the core. It needs the 128 MB SDRAM board. See
[What you need](https://bleach86.github.io/skinkmax-os/getting-started/what-you-need/).

## The hardware

| Part    | What it is                                                                                             |
| ------- | ------------------------------------------------------------------------------------------------------ |
| CPU     | VexiiRiscv, RV64IMAFDC with an MMU, bit manipulation and AES, 70 MHz, 32 KB caches                     |
| Memory  | 456 MB of the DE10-Nano's DDR3; 128 MB SDRAM for video                                                 |
| Video   | 640×480 at 60 Hz, and VGA's 400-line frame at 70 Hz; 8-, 16- and 32-bit pixels; 320-wide modes doubled |
| Sound   | a Sound Blaster 16 with its OPL3 (YMF262), and a Gravis Ultrasound (GF1) on its line input             |
| Storage | the I/O board's SD card slot, or a card image from the OSD                                             |
| Input   | the MiSTer's keyboard, mouse and six pads                                                              |
| Network | a serial port to the MiSTer's ARM side for PPP; Ethernet and a shared folder through Main              |

Each device either has the registers of one Linux already drives (Intel's
PS/2 core, DesignWare's UART, Goldfish's RTC, the standard CLINT and PLIC)
or a small driver of Skink Max's own in its kernel. The docs'
[programming reference](https://bleach86.github.io/skinkmax-os/reference/machine/)
has the address map and the registers.

### Sound

The sound card is a Sound Blaster 16, from MiSTer's ao486 core: its DSP, its
mixer and the PC's two DMA controllers.

- **Samples:** 8- or 16-bit, mono or stereo, at 4000 to 48000 Hz. The
  core brings them to the 48 kHz MiSTer's audio takes, so software plays a
  sound at its own rate.
- **FM:** the OPL3 is the card's, at the Sound Blaster's and the AdLib's
  ports.
- **Gravis Ultrasound:** a card of its own with 1 MB of sample memory,
  heard through the Sound Blaster's line input.
- **Recording:** the card records what the OPL3 and the Ultrasound play,
  and can play at the same time. `kew`, the music player, draws its spectrum
  from it.

All three can play at once. The Sound Blaster's mixer has a volume for each
and one for the whole.

Sampled sound needs the `linux-skinkmax` package at 6.18.68-r2 or later.
With an older kernel only the OPL3 and the Ultrasound are heard. Newer
kernels still drive the sound device of the cores before 20261219.
Recording needs a core from 20261220 on and the kernel at 6.18.68-r3 or
later.

### Network

- **PPP:** the serial port, through the MiSTer's UART PPP mode. It works on
  every MiSTer, wired or Wi-Fi.
- **Ethernet:** a network card whose frames pass through a window of DDR3
  that the MiSTer's main program bridges to its Ethernet port. The menu's
  Ethernet item picks the port: eth0, Off, eth1, MACVLAN or TAP.
- **Shared folder:** the MiSTer's shared folder (`games/SkinkMax/shared`,
  or `shared_folder` in `MiSTer.ini`), served over 9P through the same
  window.

Ethernet and the shared folder need a core from 20261222 on and
Main_MiSTer from 2026-12-23 on, for now its unstable nightly. Ethernet
needs the kernel at 6.18.68-r4 or later; the shared folder needs it at
6.18.68-r7 and `base-skinkmax` at 0.1-r20 or later. With an older core or
main program, Skink Max is on PPP as before.

## What's here

| Path                  | What it is                                                          |
| --------------------- | ------------------------------------------------------------------- |
| `SkinkMax.sv`         | the glue between MiSTer's framework and the machine                 |
| `rtl/skinkmax_soc.sv` | the machine: the CPU and everything it reaches                      |
| `rtl/skinkmax_*.sv`   | its parts: DDR3, SDRAM, video, sound, OPL3, card, input, UART, ...  |
| `rtl/sd_wcache.sv`    | the OSD-mounted card image's sectors, written behind and read ahead |
| `rtl/vexii/`          | the CPU, generated from VexiiRiscv, and how to regenerate it        |
| `rtl/sb16/`           | the Sound Blaster 16's DSP, mixer and DMA, from ao486_MiSTer        |
| `rtl/opl3/`           | Greg Taylor's opl3_fpga, the YMF262                                 |
| `rtl/gus/`            | nukeykt's GF1, the Gravis Ultrasound's chip                         |
| `rtl/pll*`            | the core's PLLs: the system clocks and the 70 Hz pixel clock        |
| `sys/`                | MiSTer's framework, from Template_MiSTer                            |
| `sim/`                | Verilator simulation of the machine and its parts                   |
| `tools/`              | the bring-up log reader, the RNG's health-test cutoffs              |
| `releases/`           | built cores                                                         |

`sys/` is the framework exactly as Template_MiSTer has it. The emulated SD
card is `rtl/skinkmax_sd_card.sv`, the framework's `sys/sd_card.sv` as its
own module, fixed so Linux takes it in SPI mode: CRC16 on data blocks, the
CSD and CID top byte first, ACMD51, ACMD13, CMD6's status, the OCR's voltage
window and more.

The scaler is built without its adaptive scanline filter
(`MISTER_DISABLE_ADAPTIVE` in `SkinkMax.qsf`). The core takes 84% of the
FPGA, and with the filter in, the scaler's HDMI paths missed timing.

## Building it

Quartus Prime Lite 17.0.2, as Template_MiSTer, from the command line:

```
quartus_sh --flow compile SkinkMax
```

It takes about 20 minutes and makes `output_files/SkinkMax.rbf`. Check
`output_files/SkinkMax.sta.rpt`: every clock's setup and hold slack should
be positive.

### The CPU

`rtl/vexii/VexiiRiscv.v` is generated from
[VexiiRiscv](https://github.com/SpinalHDL/VexiiRiscv) commit 0896e24a, with
one option of ours added (`rtl/vexii/relaxed-bitmanip.patch`). To make it
again, with sbt and a JDK installed:

```
VEXII=/path/to/VexiiRiscv rtl/vexii/generate.sh
```

The script applies the patch, runs the generator with Skink Max's options
(its comments say what each is for), and copies the Verilog and the AES
S-box ROMs here.

### Simulation

`sim/run.sh` builds a Verilator model of the machine, with models of the
SDRAM chips, the card and MiSTer's side, and runs a program on it. The
programs are skinkmax-os's bare-metal tests, built with `SIM=1`. It needs
Verilator 5 with `--timing`. Its comments list the options.

## Licenses

| Part                                      | License                                       |
| ----------------------------------------- | --------------------------------------------- |
| Skink Max's own files (with an SPDX line) | GPL-3.0-or-later                              |
| `sys/` and `SkinkMax.sv`, from MiSTer     | GPL, as each file says                        |
| `rtl/opl3/`                               | LGPL-3.0-or-later (`rtl/opl3/COPYING.LESSER`) |
| `rtl/gus/gf1.v`                           | GPL-2.0-or-later                              |
| `rtl/sb16/`                               | BSD, as each file says                        |
| `rtl/vexii/VexiiRiscv.v` and its ROMs     | MIT (`rtl/vexii/LICENSE`)                     |

The core as a whole is under the GPL-3.0 (`LICENSE`).
