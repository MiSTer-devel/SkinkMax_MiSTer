#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Regenerates VexiiRiscv.v, Skink Max's CPU, from a VexiiRiscv checkout.
#
#   VEXII=/path/to/VexiiRiscv [SBT=/path/to/sbt] rtl/vexii/generate.sh
#
# Generated from VexiiRiscv commit 0896e24a with relaxed-bitmanip.patch and
# posted-io.patch on top of it (both below).
# Needs sbt and a JDK (jni.h).
# The options are in the generator command below. Besides RV64GC with
# supervisor mode, branch prediction and the MMU, they give:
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
# The crypto instructions OpenSSL looks for at run time (by hwprobe):
# Zkne/Zknd, AES rounds, and Zbc/Zbkb, carry-less multiply and the bit
# shuffles, for AES-GCM; Zbb, its rotates for SHA-2 (OpenSSL's scalar SHA
# uses Zbb, not Zknh). Linux uses Zbc for CRC32c and Zbb for its string
# functions. Their results come a stage later (--relaxed-bitmanip, our own
# option, relaxed-bitmanip.patch, applied to the checkout here): in the
# first stage they widened the result mux on the forwarding path, and
# clk_sys missed 70 MHz by 0.309 ns. AES already writes back two stages on.
#
# The memory options: several refills and write-backs in flight (two
# instruction refills, four data refills, four write-backs; skinkmax_ddr's
# ID widths follow these), a store buffer, and the prefetchers, next-line for
# instructions and RPT (stride) for data. CSR 0x7FF turns the prefetchers
# off from machine mode: bit 0 the instructions', bit 1 the data's.
#
# Writes to the SDRAM are posted (--lsu-io-post, our own option,
# posted-io.patch): VexiiRiscv freezes on an uncached access until it's
# answered, some 4 cycles for a store that needs nothing back. These go into
# a queue of 8 as they commit, and to the bus from there, in order. Every
# other uncached access, a fence and an atomic wait until the queue is empty
# and answered, so what was drawn is still there before a page is flipped.
# Copying a picture to the screen goes at about twice the speed, with the
# writes combined into lines (skinkmax_io.sv): either alone does little.
set -e
: "${VEXII:?set VEXII to a VexiiRiscv checkout}"
OUT=$(cd "$(dirname "$0")" && pwd)
cd "$VEXII"
# Our generator options, once: the second patch is made on top of the first,
# so with it in, the first alone no longer comes out
if ! git apply --reverse --check "$OUT/posted-io.patch" 2>/dev/null; then
    if ! git apply --reverse --check "$OUT/relaxed-bitmanip.patch" 2>/dev/null; then
        git apply "$OUT/relaxed-bitmanip.patch"
    fi
    git apply "$OUT/posted-io.patch"
fi
"${SBT:-sbt}" "runMain vexiiriscv.Generate \
  --xlen=64 --with-rvm --with-rva --with-rvf --with-rvd --with-rvc \
  --with-supervisor --performance-counters=0 --with-rvZcbm --with-sstc \
  --div-radix=4 --with-isa zbb,zbc,zbkb --with-rvZknAes --relaxed-bitmanip \
  --with-fetch-l1 --fetch-l1-sets=64 --fetch-l1-ways=8 --fetch-l1-mem-data-width-min=64 \
  --fetch-l1-refill-count=2 --fetch-l1-hardware-prefetch=nl \
  --with-lsu-l1 --lsu-l1-sets=64 --lsu-l1-ways=8 --lsu-l1-mem-data-width-min=64 \
  --lsu-l1-refill-count=4 --lsu-l1-writeback-count=4 \
  --lsu-l1-store-buffer-slots=4 --lsu-l1-store-buffer-ops=32 --lsu-hardware-prefetch=rpt \
  --lsu-io-post=base=60000000,size=8000000 \
  --with-btb --with-ras --with-gshare --regfile-async --allow-bypass-from=0 \
  --region base=80000000,size=1c800000,main=1,exe=1 \
  --region base=2000000,size=10000,main=0,exe=0 \
  --region base=c000000,size=4000000,main=0,exe=0 \
  --region base=10000000,size=10000000,main=0,exe=0 \
  --region base=60000000,size=8000000,main=0,exe=0"
cp VexiiRiscv.v "$OUT/VexiiRiscv.v"
# The ROMs (the AES S-boxes), which VexiiRiscv.v reads with $readmemb by
# their bare names, so next to it
rm -f "$OUT"/VexiiRiscv.v_*.bin
for f in VexiiRiscv.v_*.bin; do
    [ -f "$f" ] && cp "$f" "$OUT/"
done
