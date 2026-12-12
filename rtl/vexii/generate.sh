#!/bin/sh
# Regenerates VexiiRiscv.v, Skink Max's CPU, from a VexiiRiscv checkout.
#
#   VEXII=/path/to/VexiiRiscv [SBT=/path/to/sbt] rtl/vexii/generate.sh
#
# Generated from VexiiRiscv commit 0896e24a. Needs sbt and a JDK (jni.h).
# The options are the ones measured in docs/skink-max.md (cpu_emu), plus:
# 32K 8-way caches (a way can be at most a 4K page: the caches are indexed
# with the address before translation), 64-bit memory buses to match the
# DDR3 port, the cycle and instret counters, and Skink Max's address map as
# the PMA regions
# (RAM, all 456 MB of it and no more, so an access past its end faults
# rather than reaching the DDR3 beyond the window, cached and executable;
# the CLINT, the PLIC, our devices and the
# SDRAM, which holds the framebuffer, uncached); and Zicbom, the cache-block
# instructions Linux's DMA code cleans and invalidates RAM with around a
# device's transfers. VexiiRiscv's cbo.flush only cleans (it doesn't drop
# the line); Linux's streaming DMA uses clean and inval alone. And Sstc, the
# supervisor's own timer compare (stimecmp, against the CLINT's mtime on
# rdtime), so Linux sets its next tick without a call into OpenSBI, and an
# idle kernel (NO_HZ_IDLE) sleeps until it's needed. The divider works two
# bits a cycle (radix 4): a 64-bit divide took 74 cycles at radix 2,
# measured on the board, loop included.
#
# The memory options: several refills and write-backs in flight (two
# instruction refills, four data refills, four write-backs; skinkmax_ddr's
# ID widths follow these), a store buffer, and the prefetchers, next-line for
# instructions and RPT (stride) for data. CSR 0x7FF turns the prefetchers
# off from machine mode: bit 0 the instructions', bit 1 the data's.
set -e
: "${VEXII:?set VEXII to a VexiiRiscv checkout}"
OUT=$(cd "$(dirname "$0")" && pwd)
cd "$VEXII"
"${SBT:-sbt}" "runMain vexiiriscv.Generate \
  --xlen=64 --with-rvm --with-rva --with-rvf --with-rvd --with-rvc \
  --with-supervisor --performance-counters=0 --with-rvZcbm --with-sstc \
  --div-radix=4 \
  --with-fetch-l1 --fetch-l1-sets=64 --fetch-l1-ways=8 --fetch-l1-mem-data-width-min=64 \
  --fetch-l1-refill-count=2 --fetch-l1-hardware-prefetch=nl \
  --with-lsu-l1 --lsu-l1-sets=64 --lsu-l1-ways=8 --lsu-l1-mem-data-width-min=64 \
  --lsu-l1-refill-count=4 --lsu-l1-writeback-count=4 \
  --lsu-l1-store-buffer-slots=4 --lsu-l1-store-buffer-ops=32 --lsu-hardware-prefetch=rpt \
  --with-btb --with-ras --with-gshare --regfile-async --allow-bypass-from=0 \
  --region base=80000000,size=1c800000,main=1,exe=1 \
  --region base=2000000,size=10000,main=0,exe=0 \
  --region base=c000000,size=4000000,main=0,exe=0 \
  --region base=10000000,size=10000000,main=0,exe=0 \
  --region base=60000000,size=8000000,main=0,exe=0"
cp VexiiRiscv.v "$OUT/VexiiRiscv.v"
