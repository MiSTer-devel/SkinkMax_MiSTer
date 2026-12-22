#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds and runs sim/tb_sdwc.sv: the image card's write cache
# (rtl/sd_wcache.sv) between the real sd_card and hps_io, with a model of
# Main. Prints PASS or FAIL.
# Needs Verilator 5 with --timing: YosysHQ's OSS CAD Suite in ~/oss-cad-suite,
# or VERILATOR=.
set -e
cd "$(dirname "$0")/.."
V=${VERILATOR:-$HOME/oss-cad-suite/bin/verilator}
OBJ=sim/obj_dir-sdwc
SRC="rtl/sd_wcache.sv rtl/skinkmax_sd_card.sv sys/hps_io.sv sim/altsyncram.v sim/tb_sdwc.sv"
if [ ! -x $OBJ/Vtb_sdwc ] || [ -n "$(find $SRC -newer $OBJ/Vtb_sdwc)" ]; then
	mkdir -p $OBJ
	# shellcheck disable=SC2086
	$V --binary --timing -j 0 -O2 -Wno-fatal -Wno-lint -Wno-style -Wno-USEBEFOREDECL -Wno-PROCASSWIRE \
		--top-module tb_sdwc --Mdir $OBJ -o Vtb_sdwc $SRC >$OBJ/build.log 2>&1 ||
		{ tail -30 $OBJ/build.log; exit 1; }
fi
exec $OBJ/Vtb_sdwc
