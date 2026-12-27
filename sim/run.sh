#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds the Verilator model of skinkmax_soc and its surroundings
# (sim/tb_soc.sv) once, and runs a program on it.
#   sim/run.sh program.rom [clk_sys cycle limit]
# The program is a simulation build (make SIM=1) of one of skinkmax-os's
# bare-metal tests, as ../skinkmax-os/devtest/build-sim/boot1.rom. Frames
# go to sim/frames.
#
#   TRACE_IO=1   a separate model that prints every uncached access
#   DELAYS=fast  the SDRAM board's delays at the short end of the window the
#   DELAYS=slow  controller's read timing allows (skinkmax_sdram.sv), each a
#                model of its own; the default is in between
#   BOARD=64|32  a 64 MB or 32 MB SDRAM board in place of the 128 MB one, each
#                a model of its own
#   SEED=n       repeat a run's random start (it's printed)
#   SD=FILE      a card in the SD slot holding the image FILE (sim/sd_slot_card.sv)
#   SD_BAD_CRC=n the card sends block n with a wrong CRC16, once
#   IMG=FILE     an image mounted in the OSD (sim/main_sd.sv), used in place
#                of the slot's card
#
# Needs Verilator 5 with --timing: YosysHQ's OSS CAD Suite in ~/oss-cad-suite,
# or VERILATOR=.
set -e
cd "$(dirname "$0")/.."
V=${VERILATOR:-$HOME/oss-cad-suite/bin/verilator}
OBJ=sim/obj_dir
DEFS=
case "$DELAYS" in
	"") ;;
	fast) OBJ=$OBJ-fast; DEFS="-GD_CLK=1.5 -GD_OUT=1.5 -GD_IN=0.5" ;;
	slow) OBJ=$OBJ-slow; DEFS="-GD_CLK=5.0 -GD_OUT=5.0 -GD_IN=1.8" ;;
	*) echo "DELAYS: fast or slow" >&2; exit 1 ;;
esac
case "$BOARD" in
	""|128) ;;
	64|32) OBJ=$OBJ-$BOARD; DEFS="$DEFS -GBOARD_MB=$BOARD" ;;
	*) echo "BOARD: 128, 64 or 32" >&2; exit 1 ;;
esac
if [ -n "$TRACE_IO" ]; then OBJ=$OBJ-trace; DEFS="$DEFS +define+SKINKMAX_TRACE_IO"; fi
SRC="rtl/vexii/VexiiRiscv.v rtl/skinkmax_cdc.sv rtl/skinkmax_clint.sv rtl/skinkmax_plic.sv rtl/skinkmax_spi.sv rtl/skinkmax_io.sv
	rtl/skinkmax_ddr.sv rtl/skinkmax_dma.sv rtl/skinkmax_sdram.sv rtl/skinkmax_video.sv rtl/skinkmax_rtc.sv rtl/skinkmax_ps2.sv
	rtl/skinkmax_input.sv rtl/skinkmax_rng.sv rtl/skinkmax_wdt.sv rtl/skinkmax_uart.sv rtl/skinkmax_memstat.sv
	rtl/skinkmax_opl3.sv rtl/skinkmax_soc.sv sys/hps_io.sv
	rtl/skinkmax_imgcard.sv rtl/sd_wcache.sv rtl/skinkmax_sd_card.sv sim/altsyncram.v sim/main_sd.sv
	rtl/opl3/opl3_pkg.sv rtl/opl3/afifo.v rtl/opl3/synchronizer.sv rtl/opl3/edge_detector.sv
	rtl/opl3/pipeline_sr.sv rtl/opl3/mem_simple_dual_port.sv
	rtl/opl3/mem_simple_dual_port_async_read.sv rtl/opl3/mem_multi_bank.sv
	rtl/opl3/mem_multi_bank_reset.sv rtl/opl3/clk_div.sv rtl/opl3/reset_sync.sv rtl/opl3/leds.sv
	rtl/opl3/timer.sv rtl/opl3/timers.sv rtl/opl3/trick_sw_detection.sv rtl/opl3/host_if.sv
	rtl/opl3/opl3_log_sine_lut.sv rtl/opl3/opl3_exp_lut.sv rtl/opl3/ksl_add_rom.sv
	rtl/opl3/calc_phase_inc.sv rtl/opl3/calc_envelope_shift.sv rtl/opl3/calc_rhythm_phase.sv
	rtl/opl3/tremolo.sv rtl/opl3/vibrato.sv rtl/opl3/phase_generator.sv rtl/opl3/envelope_generator.sv
	rtl/opl3/operator.sv rtl/opl3/control_operators.sv rtl/opl3/dac_prep.sv rtl/opl3/channels.sv
	rtl/opl3/opl3.sv rtl/gus/spram.sv rtl/gus/gf1.v rtl/skinkmax_gus.sv
	rtl/sb16/sound.v rtl/sb16/sound_dsp.v rtl/sb16/dma.v rtl/skinkmax_sb16_rate.sv rtl/skinkmax_sb16.sv rtl/skinkmax_mix.sv
	sim/sdram_chip.sv sim/sd_slot_card.sv sim/tb_soc.sv"
if [ ! -x $OBJ/Vtb_soc ] || [ -n "$(find $SRC -newer $OBJ/Vtb_soc)" ]; then
	mkdir -p $OBJ
	# MiSTer's hps_io and sd_card, and gf1.v, use names before declaring
	# them, which Quartus takes
	# shellcheck disable=SC2086
	$V --binary --timing -j 8 -O3 -Wno-fatal -Wno-lint -Wno-style -Wno-USEBEFOREDECL -Wno-PROCASSWIRE \
		--x-assign unique --x-initial unique \
		--top-module tb_soc --Mdir $OBJ -o Vtb_soc $DEFS $SRC >$OBJ/build.log 2>&1 ||
		{ tail -30 $OBJ/build.log; exit 1; }
fi
mkdir -p sim/frames
rm -f sim/frames/frame_*.ppm
ROM=${1:?usage: sim/run.sh program.rom [clk_sys cycle limit]}
CYCLES=${2:-400000000}
# Registers start at random values, a different set each run (SEED=n repeats one)
SEED=${SEED:-$(( $(od -An -N2 -tu2 /dev/urandom) + 1 ))}
echo "seed $SEED" >&2
exec $OBJ/Vtb_soc +verilator+rand+reset+2 +verilator+seed+$SEED +rom="$ROM" +cycles="$CYCLES" +frames=sim/frames \
	${SD:+"+sd=$SD"} ${SD_BAD_CRC:+"+sd_bad_crc=$SD_BAD_CRC"} ${IMG:+"+img=$IMG"}
