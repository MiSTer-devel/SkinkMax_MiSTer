# Skink Max: the toolchain for the bare-metal programs in sw/, included by
# their Makefiles after LIB is set. LLVM, as sw/linux builds the kernel,
# OpenSBI and init: clang, ld.lld and llvm-objcopy, version 15 or later
# (LLVM_SUFFIX picks one, -19 by default as sw/linux's).
#
# Not Debian's riscv64-unknown-elf-gcc 12.2, which these were built with
# before: at -O2 its loop invariant motion copies a loop's volatile store to
# after the loop when it moves the loop's last array store out, so a device
# register is written once more than the program says (sw/uarttest's THR
# got 65 characters for 64).

LLVM_SUFFIX ?= -19
CC      := clang$(LLVM_SUFFIX) --target=riscv64-unknown-elf
OBJCOPY := llvm-objcopy$(LLVM_SUFFIX)
# No C library and no compiler runtime: lib/libc.c has what the programs use
LDFLAGS := -nostdlib -static -fuse-ld=lld$(LLVM_SUFFIX)
