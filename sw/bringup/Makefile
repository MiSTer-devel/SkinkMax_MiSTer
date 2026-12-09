# Skink Max bring-up step 1: build/boot1.rom, the program MiSTer loads into
# RAM (copy it to the core's games folder as boot1.rom, or load it from the
# OSD). `make SIM=1` builds a short version for the simulation (sim/) into
# build-sim/: 10 CoreMark iterations and tests up to 256K.
#
# CoreMark is EEMBC's, fetched at a fixed commit into build/. Its sources are
# built as they are, except for one line: barebones/ee_printf.c's
# uart_send_char is a placeholder that stops the build with #error, and the
# build swaps that line for a write to the log.

CROSS   ?= riscv64-unknown-elf-
CC      := $(CROSS)gcc
OBJCOPY := $(CROSS)objcopy

COREMARK_URL    := https://github.com/eembc/coremark.git
COREMARK_COMMIT := 1f483d5b8316753a742cbf5590caf5bd0a4e4777
CM := build/coremark
LIB := ../lib

ARCH   := -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany
# CoreMark's flags are NaxSoftware's (VexiiRiscv's), so results compare with
# the simulation measured for docs/skink-max.md
CMFLAGS := -O2 -fno-common -funroll-loops -finline-functions -funroll-all-loops \
	-falign-functions=8 -falign-jumps=8 -falign-loops=8 -finline-limit=1000 \
	-mtune=sifive-7-series -ffast-math -fno-tree-loop-distribute-patterns \
	--param fsm-scale-path-stmts=3
CFLAGS := $(ARCH) $(CMFLAGS) -ffreestanding -fno-builtin -Wall -I $(LIB)
ifdef SIM
B := build-sim
ITER := 10
SIMDEF := -DBRINGUP_SIM
else
B := build
ITER := 0
endif

CMDEFS := -DPERFORMANCE_RUN=1 -DITERATIONS=$(ITER) -Dmain=coremark_main \
	-DFLAGS_STR='"$(CMFLAGS)"' -I coremark -I $(CM)

CM_SRCS := core_list_join.c core_main.c core_matrix.c core_state.c core_util.c
CM_OBJS := $(addprefix $(B)/cm_,$(CM_SRCS:.c=.o)) $(B)/cm_ee_printf.o $(B)/cm_cvt.o \
	$(B)/cm_portme.o $(B)/cm_modf.o

all: $(B)/boot1.rom

$(CM)/coremark.h:
	rm -rf $(CM)
	git clone -q $(COREMARK_URL) $(CM)
	git -C $(CM) checkout -q $(COREMARK_COMMIT)

# The fetch brings these in
$(addprefix $(CM)/,$(CM_SRCS)) $(CM)/barebones/ee_printf.c $(CM)/barebones/cvt.c: $(CM)/coremark.h ;

$(B)/ee_printf.c: $(CM)/barebones/ee_printf.c
	sed 's|^#error "You must implement the method uart_send_char.*|    skinkmax_log_putc(c);|' \
		$(CM)/barebones/ee_printf.c > $@
	sed -i '1i #include "skinkmax.h"' $@
	grep -q skinkmax_log_putc $@

$(B)/cm_%.o: $(CM)/%.c $(CM)/coremark.h coremark/core_portme.h
	$(CC) $(CFLAGS) $(CMDEFS) -c $< -o $@

$(B)/cm_ee_printf.o: $(B)/ee_printf.c coremark/core_portme.h
	$(CC) $(CFLAGS) $(CMDEFS) -c $< -o $@

# cvt.c formats CoreMark's floating-point results; its <math.h> is ours
$(B)/cm_cvt.o: $(CM)/barebones/cvt.c coremark/include/math.h
	$(CC) $(CFLAGS) $(CMDEFS) -I coremark/include -c $< -o $@

$(B)/cm_modf.o: coremark/modf.c coremark/include/math.h
	$(CC) $(CFLAGS) -I coremark/include -c $< -o $@

$(B)/cm_portme.o: coremark/core_portme.c coremark/core_portme.h $(LIB)/skinkmax.h $(CM)/coremark.h
	$(CC) $(CFLAGS) $(CMDEFS) -c $< -o $@

$(B)/main.o: main.c $(LIB)/skinkmax.h
	@mkdir -p $(B)
	$(CC) $(CFLAGS) $(SIMDEF) -c $< -o $@

$(B)/libc.o: $(LIB)/libc.c
	@mkdir -p $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/start.o: $(LIB)/start.S
	@mkdir -p $(B)
	$(CC) $(ARCH) -c $< -o $@

$(B)/bringup.elf: $(B)/start.o $(B)/main.o $(B)/libc.o $(CM_OBJS) $(LIB)/link.ld
	$(CC) $(ARCH) -nostdlib -T $(LIB)/link.ld $(B)/start.o $(B)/main.o $(B)/libc.o $(CM_OBJS) -lgcc -o $@

$(B)/boot1.rom: $(B)/bringup.elf
	$(OBJCOPY) -O binary $< $@

clean:
	rm -rf build build-sim

.PHONY: all clean
