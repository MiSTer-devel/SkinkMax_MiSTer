#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds and runs the random number generator's own testbench (sim/tb_rng.sv).
#   sim/rng.sh          SEED=n repeats a run's random noise (it's printed)
# Needs Verilator 5 with --timing, as sim/run.sh.
set -e
cd "$(dirname "$0")/.."
V=${VERILATOR:-$HOME/oss-cad-suite/bin/verilator}
OBJ=sim/obj_dir-rng
SRC="rtl/skinkmax_rng.sv sim/tb_rng.sv"
if [ ! -x $OBJ/Vtb_rng ] || [ -n "$(find $SRC -newer $OBJ/Vtb_rng)" ]; then
	mkdir -p $OBJ
	# shellcheck disable=SC2086
	$V --binary --timing -j 8 -O3 -Wno-fatal -Wno-lint -Wno-style \
		--top-module tb_rng --Mdir $OBJ -o Vtb_rng $SRC >$OBJ/build.log 2>&1 ||
		{ tail -30 $OBJ/build.log; exit 1; }
fi
SEED=${SEED:-$(( $(od -An -N2 -tu2 /dev/urandom) + 1 ))}
echo "seed $SEED" >&2
exec $OBJ/Vtb_rng +verilator+seed+$SEED
