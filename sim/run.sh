#!/bin/sh
# Builds the Verilator model of skinkmax_soc (once) and runs a program on it.
#   sim/run.sh [program.rom] [cycle limit]
# The default program is the bring-up's simulation build (make SIM=1 in
# sw/bringup).
# TRACE_IO=1 builds a separate model that prints every uncached access.
set -e
cd "$(dirname "$0")/.."
OBJ=sim/obj_dir
DEFS=
if [ -n "$TRACE_IO" ]; then OBJ=sim/obj_dir_trace; DEFS=+define+SKINKMAX_TRACE_IO; fi
if [ ! -x $OBJ/Vskinkmax_soc ] || [ -n "$(find rtl sim/tb_soc.cpp -newer $OBJ/Vskinkmax_soc -name '*.*v' -o -newer $OBJ/Vskinkmax_soc -name '*.cpp')" ]; then
	verilator --cc --exe --build -j 8 -O3 -Wno-fatal -Wno-WIDTH -Wno-MULTIDRIVEN \
		--x-assign unique --x-initial unique \
		--top-module skinkmax_soc --Mdir $OBJ $DEFS \
		rtl/vexii/VexiiRiscv.v rtl/skinkmax_clint.sv rtl/skinkmax_io.sv \
		rtl/skinkmax_ddr.sv rtl/skinkmax_soc.sv "$PWD/sim/tb_soc.cpp" >sim/build.log 2>&1 ||
		{ tail -30 sim/build.log; exit 1; }
fi
# Registers start at random values, a different set each run (SEED=n repeats one)
SEED=${SEED:-$(( $(od -An -N2 -tu2 /dev/urandom) + 1 ))}
echo "seed $SEED" >&2
exec $OBJ/Vskinkmax_soc +verilator+rand+reset+2 +verilator+seed+$SEED "$@"
