# Skink Max bring-up step 4: the card engine's test (main.c), build/boot1.rom
# for the board and build-sim/boot1.rom (make SIM=1) for the simulator:
#   SD=card.img SD_BAD_CRC=3000 sim/run.sh sw/sdtest/build-sim/boot1.rom
# It uses the boot loader's byte-by-byte card code (../boot/sd.c) to check
# the engine against.

CROSS   ?= riscv64-unknown-elf-
CC      := $(CROSS)gcc
OBJCOPY := $(CROSS)objcopy
LIB     := ../lib
BOOT    := ../boot

ARCH   := -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany
CFLAGS := $(ARCH) -O2 -ffreestanding -fno-builtin -Wall -I $(LIB) -I $(BOOT)
ifdef SIM
B := build-sim
CFLAGS += -DSDTEST_SIM
else
B := build
endif

OBJS := $(B)/start.o $(B)/main.o $(B)/sd.o $(B)/log.o $(B)/libc.o

all: $(B)/boot1.rom

$(B)/main.o: main.c $(LIB)/skinkmax.h $(LIB)/log.h $(BOOT)/sd.h
	@mkdir -p $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/sd.o: $(BOOT)/sd.c $(BOOT)/sd.h $(LIB)/skinkmax.h
	@mkdir -p $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/%.o: $(LIB)/%.c $(LIB)/skinkmax.h $(LIB)/log.h
	@mkdir -p $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/start.o: $(LIB)/start.S
	@mkdir -p $(B)
	$(CC) $(ARCH) -c $< -o $@

$(B)/sdtest.elf: $(OBJS) $(LIB)/link.ld
	$(CC) $(ARCH) -nostdlib -T $(LIB)/link.ld $(OBJS) -lgcc -o $@

$(B)/boot1.rom: $(B)/sdtest.elf
	$(OBJCOPY) -O binary $< $@

clean:
	rm -rf build build-sim

.PHONY: all clean
