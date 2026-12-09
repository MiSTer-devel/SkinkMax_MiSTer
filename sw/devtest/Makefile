# Skink Max bring-up step 5: the test of the clock, the keyboard, the mouse
# and pads, and the sound (main.c), build/boot1.rom for the board and
# build-sim/boot1.rom (make SIM=1) for the simulator:
#   sim/run.sh sw/devtest/build-sim/boot1.rom

CROSS   ?= riscv64-unknown-elf-
CC      := $(CROSS)gcc
OBJCOPY := $(CROSS)objcopy
LIB     := ../lib

ARCH   := -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany
CFLAGS := $(ARCH) -O2 -ffreestanding -fno-builtin -Wall -I $(LIB)
ifdef SIM
B := build-sim
CFLAGS += -DDEVTEST_SIM
else
B := build
endif

OBJS := $(B)/start.o $(B)/main.o $(B)/log.o $(B)/libc.o

all: $(B)/boot1.rom

$(B)/main.o: main.c $(LIB)/skinkmax.h $(LIB)/log.h
	@mkdir -p $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/%.o: $(LIB)/%.c $(LIB)/skinkmax.h $(LIB)/log.h
	@mkdir -p $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/start.o: $(LIB)/start.S
	@mkdir -p $(B)
	$(CC) $(ARCH) -c $< -o $@

$(B)/devtest.elf: $(OBJS) $(LIB)/link.ld
	$(CC) $(ARCH) -nostdlib -T $(LIB)/link.ld $(OBJS) -lgcc -o $@

$(B)/boot1.rom: $(B)/devtest.elf
	$(OBJCOPY) -O binary $< $@

clean:
	rm -rf build build-sim

.PHONY: all clean
