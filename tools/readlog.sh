#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Prints Skink Max's bring-up log (rtl/skinkmax_io.sv) from a running MiSTer.
#   tools/readlog.sh root@mister
# The log is in the FPGA's DDR3 window at 0x3FFF0000: a 64-bit count of the
# bytes logged, then the bytes. The ARM side's Linux reaches it through
# /dev/mem; that range is outside its own RAM (mem=511M). read() on /dev/mem
# fails there (EFAULT), so the MiSTer's python3 maps it instead.
set -e
: "${1:?usage: tools/readlog.sh user@mister}"
ssh "$1" python3 - <<'EOF'
import mmap, os, sys
f = os.open("/dev/mem", os.O_RDONLY | os.O_SYNC)
m = mmap.mmap(f, 65536, mmap.MAP_SHARED, mmap.PROT_READ, offset=0x3FFF0000)
n = min(int.from_bytes(m[:8], "little"), 65536 - 8)
sys.stdout.write(m[8:8 + n].decode("ascii", "replace"))
EOF
