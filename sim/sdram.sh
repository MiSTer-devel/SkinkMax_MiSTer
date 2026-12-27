#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds and runs sim/tb_sdram.sv, the SDRAM controller
# (rtl/skinkmax_sdram.sv) under random traffic, on each of MiSTer's SDRAM
# boards: 128, 64 and 32 MB. Prints PASS or FAIL for each.
# Needs Verilator 5 with --timing: YosysHQ's OSS CAD Suite in ~/oss-cad-suite,
# or VERILATOR=. SEED=n repeats a run (it's printed), N= is its rounds.
set -e
cd "$(dirname "$0")/.."
V=${VERILATOR:-$HOME/oss-cad-suite/bin/verilator}
SRC="rtl/skinkmax_sdram.sv sim/sdram_chip.sv sim/tb_sdram.sv"
SEED=${SEED:-$(( $(od -An -N2 -tu2 /dev/urandom) + 1 ))}
echo "seed $SEED"
one() {
	OBJ=sim/obj_dir-sdram$1
	if [ ! -x $OBJ/Vtb_sdram ] || [ -n "$(find $SRC -newer $OBJ/Vtb_sdram)" ]; then
		mkdir -p $OBJ
		# shellcheck disable=SC2086
		$V --binary --timing -j 2 -O2 -Wno-fatal -Wno-lint -Wno-style -GBOARD_MB="$1" \
			--top-module tb_sdram --Mdir $OBJ -o Vtb_sdram $SRC >$OBJ/build.log 2>&1 ||
			{ tail -30 $OBJ/build.log; echo "$1 MB board: FAIL, it doesn't build"; return; }
	fi
	$OBJ/Vtb_sdram +verilator+seed+"$SEED" ${N:+"+n=$N"} >$OBJ/run.log 2>&1 || true
	grep -v '^- ' $OBJ/run.log
}
for b in 128 64 32; do one $b & done
wait
