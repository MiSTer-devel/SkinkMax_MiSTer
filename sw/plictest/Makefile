# Skink Max bring-up step 3: build/boot1.rom, the PLIC test (main.c),
# a program MiSTer loads into RAM (copy it to the core's games folder as
# boot1.rom, or load it from the OSD). `make SIM=1` builds a short version
# for the simulation (sim/) into build-sim/, counting fewer interrupts.

LIB     := ../lib
include $(LIB)/toolchain.mk

ARCH   := -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany
CFLAGS := $(ARCH) -O2 -ffreestanding -fno-builtin -Wall -I $(LIB)
ifdef SIM
B := build-sim
CFLAGS += -DPLICTEST_SIM
else
B := build
endif

OBJS := $(B)/start.o $(B)/main.o $(B)/log.o $(B)/libc.o

all: $(B)/boot1.rom

$(B)/%.o: %.c $(LIB)/skinkmax.h $(LIB)/log.h
	@mkdir -p $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/%.o: $(LIB)/%.c $(LIB)/skinkmax.h $(LIB)/log.h
	@mkdir -p $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/start.o: $(LIB)/start.S
	@mkdir -p $(B)
	$(CC) $(ARCH) -c $< -o $@

$(B)/plictest.elf: $(OBJS) $(LIB)/link.ld
	$(CC) $(ARCH) $(LDFLAGS) -T $(LIB)/link.ld $(OBJS) -o $@

$(B)/boot1.rom: $(B)/plictest.elf
	$(OBJCOPY) -O binary $< $@

clean:
	rm -rf build build-sim

.PHONY: all clean
