# Skink Max's boot loader: build/boot1.rom, the program MiSTer loads into RAM
# (copy it to the core's games folder as boot1.rom). It loads SKINKMAX.BIN
# from the card (main.c). Built with the bare-metal GCC, as the other
# bring-up programs.
#
# ../lib/font8x8_basic.h is Daniel Hepper's public domain 8x8 font
# (github.com/dhepper/font8x8, commit 8e279d2), as it is.

CROSS   ?= riscv64-unknown-elf-
CC      := $(CROSS)gcc
OBJCOPY := $(CROSS)objcopy
LIB     := ../lib

ARCH   := -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany
CFLAGS := $(ARCH) -O2 -ffreestanding -fno-builtin -Wall -I $(LIB)
B := build

OBJS := $(B)/start.o $(B)/main.o $(B)/sd.o $(B)/log.o $(B)/libc.o

all: $(B)/boot1.rom

$(B)/%.o: %.c sd.h $(LIB)/skinkmax.h $(LIB)/log.h $(LIB)/font8x8_basic.h
	@mkdir -p $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/%.o: $(LIB)/%.c $(LIB)/skinkmax.h $(LIB)/log.h
	@mkdir -p $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/start.o: start.S
	@mkdir -p $(B)
	$(CC) $(ARCH) -c $< -o $@

$(B)/boot.elf: $(OBJS) link.ld
	$(CC) $(ARCH) -nostdlib -T link.ld $(OBJS) -lgcc -o $@

$(B)/boot1.rom: $(B)/boot.elf
	$(OBJCOPY) -O binary $< $@

clean:
	rm -rf build

.PHONY: all clean
